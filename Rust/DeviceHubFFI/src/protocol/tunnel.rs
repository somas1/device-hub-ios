use std::{
    io,
    net::IpAddr,
    pin::Pin,
    task::{Context, Poll},
    time::Duration,
};

use idevice::{ReadWrite, tcp};
use tokio::{
    io::{AsyncRead, AsyncWrite, AsyncWriteExt, ReadBuf},
    sync::oneshot,
};

const CONNECTION_CLOSE_TIMEOUT: Duration = Duration::from_secs(3);

pub(super) struct SessionTunnel<T> {
    pub(super) adapter: tcp::handle::AdapterHandle,
    transport: oneshot::Receiver<T>,
}

impl<T: ReadWrite + 'static> SessionTunnel<T> {
    pub(super) fn new(transport: T, host: IpAddr, peer: IpAddr, mss: usize) -> Self {
        let (return_transport, transport_returned) = oneshot::channel();
        let transport = AdapterTransport(Some((transport, return_transport)));
        let mut adapter = tcp::adapter::Adapter::new(Box::new(transport), host, peer);
        adapter.set_mss(mss);
        Self {
            adapter: adapter.to_async_handle(),
            transport: transport_returned,
        }
    }

    /// Run after the session's service handles have dropped. Their FIN
    /// requests precede the adapter's exit request in its command queue.
    /// Return the existing enqueue result for screenshot completion.
    pub(super) async fn close(mut self, mut outer: impl AsyncWrite + Unpin) -> io::Result<()> {
        let mut requested = Ok(());
        let _ = tokio::time::timeout(CONNECTION_CLOSE_TIMEOUT, async {
            requested = self.adapter.close().await;
            if let Ok(mut transport) = self.transport.await {
                // The adapter is finished with the transport. Shutdown also
                // flushes the native TLS stream's last buffered record.
                let _ = transport.shutdown().await;
            }
            let _ = outer.shutdown().await;
        })
        .await;
        requested
    }
}

/// jktcp's handle can request task exit but cannot await it or recover the
/// underlying transport. Return that transport when the adapter drops it.
#[derive(Debug)]
struct AdapterTransport<T>(Option<(T, oneshot::Sender<T>)>);

impl<T> AdapterTransport<T> {
    fn inner(&mut self) -> &mut T {
        &mut self.0.as_mut().expect("adapter owns its transport").0
    }
}

impl<T: AsyncRead + Unpin> AsyncRead for AdapterTransport<T> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        Pin::new(self.inner()).poll_read(cx, buf)
    }
}

impl<T: AsyncWrite + Unpin> AsyncWrite for AdapterTransport<T> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bytes: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(self.inner()).poll_write(cx, bytes)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(self.inner()).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(self.inner()).poll_shutdown(cx)
    }
}

impl<T> Drop for AdapterTransport<T> {
    fn drop(&mut self) {
        if let Some((transport, return_transport)) = self.0.take() {
            let _ = return_transport.send(transport);
        }
    }
}
