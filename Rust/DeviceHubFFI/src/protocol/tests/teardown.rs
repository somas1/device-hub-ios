use super::*;
use crate::model::HardwareButtonIntent;
use idevice::tcp::packets::{Ipv6Packet, ProtocolNumber, TcpFlags, TcpPacket};
use idevice::{xpc, xpc::XPCMessage};
use std::{
    io,
    pin::Pin,
    sync::Arc,
    task::{Context, Poll},
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, DuplexStream, ReadBuf},
    time::Instant,
};

const DISPLAY_PORT: u16 = 10001;
const UNIVERSAL_PORT: u16 = 10002;
const INDIGO_PORT: u16 = 10003;
const ORIENTATION_PORT: u16 = 10004;
const SCREENSHOT_PORT: u16 = 10005;
const HOST: Ipv6Addr = Ipv6Addr::LOCALHOST;
const PEER: Ipv6Addr = Ipv6Addr::new(0x2001, 0xdb8, 0, 0, 0, 0, 0, 2);
// One synthetic transparent pixel.
const TEST_PNG: &[u8] = &[
    137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0,
    0, 0, 31, 21, 196, 137, 0, 0, 0, 11, 73, 68, 65, 84, 120, 156, 99, 96, 0, 2, 0, 0, 5, 0, 1,
    122, 94, 171, 63, 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130,
];

fn handshake() -> RsdHandshake {
    let services = [
        (DISPLAY_SERVICE, DISPLAY_PORT),
        (UNIVERSAL_HID_SERVICE, UNIVERSAL_PORT),
        (INDIGO_HID_SERVICE, INDIGO_PORT),
        (ORIENTATION_SERVICE, ORIENTATION_PORT),
        (SCREENSHOT_SERVICE, SCREENSHOT_PORT),
    ]
    .into_iter()
    .map(|(name, port)| {
        (
            name.into(),
            idevice::rsd::RsdService {
                entitlement: String::new(),
                port,
                uses_remote_xpc: true,
                features: None,
                service_version: None,
            },
        )
    })
    .collect();
    RsdHandshake {
        services,
        protocol_version: 7,
        properties: HashMap::new(),
        uuid: String::new(),
    }
}

/// Consume complete IPv6 packets from the fake tunnel's peer end.
async fn read_tcp(tunnel: &mut DuplexStream) -> Option<TcpPacket> {
    loop {
        let mut header = [0; 40];
        if tunnel.read(&mut header[..1]).await.unwrap() == 0 {
            return None;
        }
        tunnel.read_exact(&mut header[1..]).await.unwrap();
        assert_eq!(header[0] >> 4, 6);
        let mut payload = vec![0; u16::from_be_bytes([header[4], header[5]]) as usize];
        tunnel.read_exact(&mut payload).await.unwrap();
        if header[6] == ProtocolNumber::Tcp as u8 {
            return Some(TcpPacket::parse(&payload).unwrap());
        }
    }
}

async fn reply(
    tunnel: &mut DuplexStream,
    packet: &TcpPacket,
    sequence: u32,
    payload: &[u8],
    reset: bool,
) {
    let tcp = TcpPacket::create(
        PEER.into(),
        HOST.into(),
        packet.destination_port,
        packet.source_port,
        sequence,
        packet
            .sequence_number
            .wrapping_add(packet.payload.len() as u32 + u32::from(packet.flags.syn)),
        TcpFlags {
            ack: true,
            syn: packet.flags.syn,
            psh: !payload.is_empty(),
            rst: reset,
            ..Default::default()
        },
        u16::MAX,
        &[],
        payload,
    );
    tunnel
        .write_all(&Ipv6Packet::create(
            PEER,
            HOST,
            ProtocolNumber::Tcp,
            64,
            &tcp,
        ))
        .await
        .unwrap();
}

/// The production RemoteXPC clients consume replies on HTTP/2 stream 3.
fn xpc_reply(message: impl Into<XPCObject>) -> Vec<u8> {
    let body = XPCMessage::new(None, Some(message.into()), Some(1))
        .encode(1)
        .unwrap();
    let mut frame = (body.len() as u32).to_be_bytes()[1..].to_vec();
    frame.extend_from_slice(&[0, 0, 0, 0, 0, 3]);
    frame.extend_from_slice(&body);
    frame
}

fn service_replies(port: u16) -> Vec<u8> {
    match port {
        DISPLAY_PORT => {
            // A zlib-compressed HEVC group with SSRC 3 and payload type 100.
            let media_blob = vec![
                120, 156, 211, 226, 224, 96, 150, 98, 225, 72, 81, 224, 3, 0, 4, 149, 0, 246,
            ];
            let mut answer = Vec::new();
            plist::to_writer_binary(
                &mut answer,
                &plist::Dictionary::from_iter([(
                    "avcMediaStreamNegotiatorMediaBlob".to_owned(),
                    plist::Value::Data(media_blob),
                )]),
            )
            .unwrap();
            let mut replies = xpc_reply(xpc!({"CoreDevice.output": {"started": true}}));
            replies.extend(xpc_reply(xpc!({
                "CoreDevice.output": {"negotiatorAnswer": XPCObject::Data(answer)}
            })));
            replies
        }
        UNIVERSAL_PORT => xpc_reply(xpc!({"serviceID": 1u64})),
        INDIGO_PORT => Vec::new(),
        ORIENTATION_PORT => xpc_reply(xpc!({
            "currentDeviceOrientation": "portrait",
            "currentDeviceNonFlatOrientation": "portrait",
            "currentDeviceOrientationLocked": false
        })),
        SCREENSHOT_PORT => xpc_reply(xpc!({
            "CoreDevice.output": {"image": XPCObject::Data(TEST_PNG.to_vec())}
        })),
        _ => panic!("Unexpected service port {port}"),
    }
}

fn button_state(packet: &TcpPacket) -> Option<u64> {
    if packet.destination_port != INDIGO_PORT || packet.payload.first() != Some(&0) {
        return None;
    }
    let message = XPCMessage::decode(packet.payload.get(9..)?).ok()?.message?;
    let dictionary = message.as_dictionary()?;
    match dictionary.get("messageType")? {
        XPCObject::String(name) if name == "IndigoButtonEvent" => {}
        _ => return None,
    }
    match dictionary.get("payload")?.as_dictionary()?.get("state")? {
        XPCObject::UInt64(state) => Some(*state),
        _ => None,
    }
}

/// The real jktcp sender controls sequence numbers, segmentation and the FINs.
/// The fake target answers the SYN and supplies only the service replies needed
/// to reach the ready loop. It returns when it sees a held input on the wire.
async fn serve_until_cancel(
    tunnel: &mut DuplexStream,
    cancel: tokio::sync::watch::Sender<bool>,
    reject_release: bool,
    screenshot_only: bool,
) -> Instant {
    let mut next_sequence = HashMap::new();
    while let Some(packet) = read_tcp(tunnel).await {
        assert!(!packet.flags.rst);
        // Screenshot-first closes its own service immediately after capture.
        if packet.flags.fin {
            assert_eq!(packet.destination_port, SCREENSHOT_PORT);
            continue;
        }
        if packet.flags.syn {
            assert!(next_sequence.insert(packet.destination_port, 1).is_none());
            reply(tunnel, &packet, 0, &[], false).await;
        } else if !packet.payload.is_empty() {
            let sequence = next_sequence.get_mut(&packet.destination_port).unwrap();
            let replies = if *sequence == 1 {
                service_replies(packet.destination_port)
            } else {
                Vec::new()
            };
            let state = button_state(&packet);
            reply(
                tunnel,
                &packet,
                *sequence,
                &replies,
                state.is_some() && reject_release,
            )
            .await;
            if screenshot_only {
                assert_eq!(packet.destination_port, SCREENSHOT_PORT);
                return Instant::now();
            }
            *sequence += replies.len() as u32;
            if let Some(state) = state {
                assert_eq!(state, 1, "The peer expected a held button");
                if reject_release {
                    // Wait until jktcp has processed the peer's RST and retired
                    // that stream, so the subsequent release write fails.
                    while let Some(packet) = read_tcp(tunnel).await {
                        if packet.destination_port == INDIGO_PORT && packet.flags.fin {
                            break;
                        }
                    }
                }
                let started = Instant::now();
                cancel.send(true).unwrap();
                return started;
            }
        }
    }
    panic!("The tunnel closed before the held input reached the peer");
}

#[derive(Debug)]
struct ObservedTransport {
    inner: DuplexStream,
    connection: Connection,
    shutdowns: Arc<Mutex<Vec<Connection>>>,
    block_shutdown: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Connection {
    Tunnel,
    RemotePairing,
}

impl AsyncRead for ObservedTransport {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_read(cx, buf)
    }
}

impl AsyncWrite for ObservedTransport {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bytes: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.inner).poll_write(cx, bytes)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        {
            let mut shutdowns = self.shutdowns.lock().unwrap();
            if shutdowns.last() != Some(&self.connection) {
                shutdowns.push(self.connection);
            }
        }
        if self.block_shutdown {
            // Model a final record blocked on transport backpressure from a
            // peer that has stopped responding.
            return Poll::Pending;
        }
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

fn worker_runtime() -> tokio::runtime::Runtime {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .start_paused(true)
        .build()
        .unwrap()
}

struct RemoteRun {
    result: Result<(), PublicFailure>,
    retained_failure: Option<PublicFailure>,
    elapsed: Duration,
    peer: DuplexStream,
    outer_peer: DuplexStream,
    shutdowns: Vec<Connection>,
}

fn run_remote_fixture(mode: RemoteMode, reject_release: bool, block_shutdown: bool) -> RemoteRun {
    // The debug RemoteXPC and jktcp futures store packet buffers inline.
    std::thread::Builder::new()
        .stack_size(8 * 1024 * 1024)
        .spawn(move || run_remote_worker(mode, reject_release, block_shutdown))
        .unwrap()
        .join()
        .unwrap_or_else(|panic| std::panic::resume_unwind(panic))
}

fn run_remote_worker(mode: RemoteMode, reject_release: bool, block_shutdown: bool) -> RemoteRun {
    let runtime = worker_runtime();
    let outcome = runtime.block_on(async {
        let (mut peer, transport) = tokio::io::duplex(64 * 1024);
        let (outer_peer, outer) = tokio::io::duplex(64);
        let shutdowns = Arc::new(Mutex::new(Vec::new()));
        let transport = ObservedTransport {
            inner: transport,
            connection: Connection::Tunnel,
            shutdowns: Arc::clone(&shutdowns),
            block_shutdown,
        };
        let outer = ObservedTransport {
            inner: outer,
            connection: Connection::RemotePairing,
            shutdowns: Arc::clone(&shutdowns),
            block_shutdown: false,
        };
        let tunnel = SessionTunnel::new(transport, HOST.into(), PEER.into(), 1220);
        let (controls, sender, _input_ready) = crate::session::control_gate_test_fixture();
        let screenshot_only = matches!(mode, RemoteMode::Screenshot);
        if !screenshot_only {
            sender
                .send(ControlCommand::HardwareButton(HardwareButtonIntent {
                    button: DhHardwareButton::Home,
                    phase: DhButtonPhase::Down,
                }))
                .await
                .unwrap();
        }
        let (cancel, cancellation) = tokio::sync::watch::channel(false);
        let fixture = EventEmitterTestFixture::new();
        let emitter = fixture.emitter();
        let media = MediaEmitter::test_fixture(
            DhGeneration { high: 1, low: 2 },
            None,
            std::ptr::null_mut(),
        );
        let mut handshake = handshake();
        let session = Box::pin(run_prepared_remote(
            mode,
            tunnel,
            outer,
            &DeveloperReady,
            &mut handshake,
            false,
            &emitter,
            &media,
            controls,
            Some(cancellation),
        ));
        let serve = serve_until_cancel(&mut peer, cancel, reject_release, screenshot_only);
        let (result, started) = tokio::time::timeout(Duration::from_secs(6), async {
            tokio::join!(session, serve)
        })
        .await
        .expect("The worker did not finish before the test deadline");
        RemoteRun {
            result,
            retained_failure: *emitter.cleanup_failure_slot().lock().unwrap(),
            elapsed: started.elapsed(),
            peer,
            outer_peer,
            shutdowns: shutdowns.lock().unwrap().clone(),
        }
    });
    // The worker gives its adapter no more runtime once its future is done.
    drop(runtime);
    outcome
}

fn live_cancel(reject_release: bool, block_shutdown: bool) -> RemoteRun {
    run_remote_fixture(RemoteMode::ControlStream, reject_release, block_shutdown)
}

#[test]
fn orderly_live_cancel_releases_input_then_sends_service_fins_then_tunnel_eof() {
    let mut run = live_cancel(false, false);
    run.result.unwrap();
    worker_runtime().block_on(async {
        let mut released = false;
        let mut finished = BTreeSet::new();
        while let Some(packet) = read_tcp(&mut run.peer).await {
            assert!(!packet.flags.rst, "A service was reset during teardown");
            if let Some(state) = button_state(&packet) {
                assert!(finished.is_empty(), "A service closed before input release");
                assert_eq!(state, 3, "The peer expected a cancelled button");
                released = true;
            }
            if packet.flags.fin {
                assert!(released, "A service closed before input release");
                assert!(finished.insert(packet.destination_port), "Duplicate FIN");
            }
        }
        assert!(released, "The peer never received input release");
        assert_eq!(
            finished,
            BTreeSet::from([DISPLAY_PORT, UNIVERSAL_PORT, INDIGO_PORT, ORIENTATION_PORT]),
            "The tunnel reached EOF without orderly FINs for the live service streams"
        );
        assert_eq!(run.outer_peer.read(&mut [0]).await.unwrap(), 0);
    });
    assert_eq!(
        run.shutdowns,
        [Connection::Tunnel, Connection::RemotePairing]
    );
}

#[test]
fn live_close_is_bounded_when_the_peer_stops_responding() {
    let run = live_cancel(false, true);
    run.result.unwrap();
    assert_eq!(run.shutdowns, [Connection::Tunnel]);
    assert!(run.elapsed <= Duration::from_secs(3));
}

#[test]
fn live_close_preserves_input_release_success_and_failure() {
    let succeeded = live_cancel(false, false);
    succeeded.result.unwrap();
    assert!(succeeded.retained_failure.is_none());
    let failed = live_cancel(true, false);
    for failure in [failed.result.unwrap_err(), failed.retained_failure.unwrap()] {
        assert_eq!(
            (failure.code, failure.stage),
            ("input_delivery_failed", "input_cleanup")
        );
    }
    for shutdowns in [succeeded.shutdowns, failed.shutdowns] {
        assert_eq!(shutdowns, [Connection::Tunnel, Connection::RemotePairing]);
    }
}

#[test]
fn live_close_sends_only_a_fin_to_display_service() {
    let mut run = live_cancel(false, false);
    run.result.unwrap();
    let fin = worker_runtime().block_on(async {
        let mut fin = false;
        while let Some(packet) = read_tcp(&mut run.peer).await {
            if packet.destination_port == DISPLAY_PORT {
                assert!(
                    packet.payload.is_empty(),
                    "DisplayService received a teardown request"
                );
                fin |= packet.flags.fin;
            }
        }
        fin
    });
    assert!(fin, "DisplayService teardown must be an orderly FIN");
}

#[test]
fn screenshot_completion_sends_the_service_fin_and_shuts_down_the_tunnel() {
    let mut run = run_remote_fixture(RemoteMode::Screenshot, false, false);
    run.result.unwrap();
    let fin = worker_runtime().block_on(async {
        let mut fin = false;
        while let Some(packet) = read_tcp(&mut run.peer).await {
            assert_eq!(packet.destination_port, SCREENSHOT_PORT);
            assert!(!packet.flags.rst);
            fin |= packet.flags.fin;
        }
        fin
    });
    assert!(fin, "Screenshot tunnel reached EOF before its service FIN");
    assert_eq!(
        run.shutdowns,
        [Connection::Tunnel, Connection::RemotePairing]
    );
}
