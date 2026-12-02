// SPDX-License-Identifier: MPL-2.0

use crate::Error;
use futures_util::{SinkExt, StreamExt};
use tokio::net::TcpStream;
use tokio_tungstenite::{MaybeTlsStream, WebSocketStream, connect_async, tungstenite::Message};

/// A WebSocket data frame. Text-only transports retain their default implementation.
pub enum TransportFrame {
    Text(String),
    Binary(Vec<u8>),
}

/// Reliable ordered text transport used by [`crate::PhoenixClient`].
pub trait TextTransport: Send {
    fn send_text(&mut self, text: String) -> impl Future<Output = Result<(), Error>> + Send;
    fn recv_text(&mut self) -> impl Future<Output = Result<Option<String>, Error>> + Send;
    fn send_binary(&mut self, _bytes: Vec<u8>) -> impl Future<Output = Result<(), Error>> + Send {
        async { Err(Error::Protocol("binary transport unavailable".into())) }
    }
    fn recv_frame(&mut self) -> impl Future<Output = Result<Option<TransportFrame>, Error>> + Send {
        async { Ok(self.recv_text().await?.map(TransportFrame::Text)) }
    }
    fn close(&mut self) -> impl Future<Output = Result<(), Error>> + Send;
}

/// Tokio/Tungstenite WebSocket transport supplied with this crate.
pub struct WebSocketTransport {
    pub(crate) socket: WebSocketStream<MaybeTlsStream<TcpStream>>,
}

impl WebSocketTransport {
    pub async fn connect(endpoint: impl AsRef<str>) -> Result<Self, Error> {
        let (socket, _) = connect_async(endpoint.as_ref()).await?;
        Ok(Self { socket })
    }
}

impl TextTransport for WebSocketTransport {
    async fn send_text(&mut self, text: String) -> Result<(), Error> {
        self.socket.send(Message::Text(text.into())).await?;
        Ok(())
    }

    async fn recv_text(&mut self) -> Result<Option<String>, Error> {
        match self.recv_frame().await? {
            Some(TransportFrame::Text(text)) => Ok(Some(text)),
            Some(TransportFrame::Binary(_)) => {
                Err(Error::Protocol("unexpected binary on a text lane".into()))
            }
            None => Ok(None),
        }
    }

    async fn send_binary(&mut self, bytes: Vec<u8>) -> Result<(), Error> {
        self.socket.send(Message::Binary(bytes.into())).await?;
        Ok(())
    }

    async fn recv_frame(&mut self) -> Result<Option<TransportFrame>, Error> {
        loop {
            match self.socket.next().await {
                Some(Ok(Message::Text(text))) => {
                    return Ok(Some(TransportFrame::Text(text.to_string())));
                }
                Some(Ok(Message::Binary(bytes))) => {
                    return Ok(Some(TransportFrame::Binary(bytes.to_vec())));
                }
                Some(Ok(Message::Close(_))) | None => return Ok(None),
                Some(Ok(_)) => continue,
                Some(Err(error)) => return Err(error.into()),
            }
        }
    }

    async fn close(&mut self) -> Result<(), Error> {
        self.socket.close(None).await?;
        Ok(())
    }
}
