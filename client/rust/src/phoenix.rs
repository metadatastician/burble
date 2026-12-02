// SPDX-License-Identifier: MPL-2.0

use crate::{Error, TextTransport, TransportFrame};
use serde_json::{Value, json};
use std::{collections::VecDeque, time::Duration};
use tokio::time::{Instant, timeout};

const REPLY_TIMEOUT: Duration = Duration::from_secs(10);
const HEARTBEAT_AFTER: Duration = Duration::from_secs(15);

pub(crate) enum Reply {
    Json(Value),
    Binary(Vec<u8>),
}

impl Reply {
    pub(crate) fn json(self) -> Result<Value, Error> {
        match self {
            Self::Json(value) => Ok(value),
            Self::Binary(data) => Err(Error::Protocol(format!(
                "expected a text control reply, received {} binary bytes",
                data.len()
            ))),
        }
    }
}

enum Incoming {
    Text(Option<String>, Option<String>, String, String, Value),
    BinaryReply(String, Vec<u8>),
}

/// Non-reply message received on the joined channel.
#[derive(Debug, Clone, PartialEq)]
pub struct Broadcast {
    pub event: String,
    pub payload: Value,
}

/// Minimal single-channel implementation of the Phoenix V2 JSON protocol.
pub struct PhoenixClient<T: TextTransport> {
    transport: T,
    topic: Option<String>,
    join_ref: Option<String>,
    next_ref: u64,
    pending: VecDeque<Broadcast>,
    heartbeat_ref: Option<String>,
    last_send: Instant,
}

impl<T: TextTransport> PhoenixClient<T> {
    pub fn new(transport: T) -> Self {
        Self {
            transport,
            topic: None,
            join_ref: None,
            next_ref: 0,
            pending: VecDeque::new(),
            heartbeat_ref: None,
            last_send: Instant::now(),
        }
    }

    fn take_ref(&mut self) -> String {
        self.next_ref += 1;
        self.next_ref.to_string()
    }

    async fn send_frame(
        &mut self,
        join_ref: Option<&str>,
        msg_ref: &str,
        topic: &str,
        event: &str,
        payload: Value,
    ) -> Result<(), Error> {
        let frame = serde_json::to_string(&json!([join_ref, msg_ref, topic, event, payload]))?;
        self.transport.send_text(frame).await?;
        self.last_send = Instant::now();
        Ok(())
    }

    async fn read_frame(&mut self) -> Result<Incoming, Error> {
        let text = match self.transport.recv_frame().await?.ok_or(Error::Closed)? {
            TransportFrame::Text(text) => text,
            TransportFrame::Binary(bytes) => return self.binary_reply(&bytes),
        };
        let value: Value = serde_json::from_str(&text)?;
        let Value::Array(mut parts) = value else {
            return Err(Error::Protocol(format!("frame is not an array: {text}")));
        };
        if parts.len() != 5 {
            return Err(Error::Protocol(format!(
                "frame has {} elements, expected 5",
                parts.len()
            )));
        }
        let payload = parts.pop().expect("length checked");
        let event = take_string(parts.pop().expect("length checked"), "event")?;
        let topic = take_string(parts.pop().expect("length checked"), "topic")?;
        let msg_ref = parts
            .pop()
            .expect("length checked")
            .as_str()
            .map(str::to_owned);
        let join_ref = parts.pop().and_then(|v| v.as_str().map(str::to_owned));
        Ok(Incoming::Text(join_ref, msg_ref, topic, event, payload))
    }

    fn binary_reply(&self, bytes: &[u8]) -> Result<Incoming, Error> {
        let invalid = || Error::Protocol("invalid Phoenix binary reply".into());
        let [1, a, b, c, d, rest @ ..] = bytes else {
            return Err(invalid());
        };
        if bytes.len() > 65_536 {
            return Err(invalid());
        }
        let mut tail = rest;
        let mut fields = Vec::with_capacity(4);
        for size in [a, b, c, d] {
            let (field, body) = tail.split_at_checked(*size as usize).ok_or_else(invalid)?;
            fields.push(std::str::from_utf8(field).map_err(|_| invalid())?);
            tail = body;
        }
        if self.join_ref.as_deref() != Some(fields[0])
            || self.topic.as_deref() != Some(fields[2])
            || fields[1].is_empty()
            || fields[3] != "ok"
        {
            return Err(invalid());
        }
        Ok(Incoming::BinaryReply(fields[1].to_owned(), tail.to_vec()))
    }

    fn classify(
        &mut self,
        incoming: Incoming,
        expected: Option<(&str, &str)>,
    ) -> Result<Classified, Error> {
        let (join_ref, msg_ref, topic, event, payload) = match incoming {
            Incoming::BinaryReply(msg_ref, bytes) => {
                return Ok(Classified::Reply {
                    msg_ref,
                    response: Ok(Reply::Binary(bytes)),
                });
            }
            Incoming::Text(j, r, t, e, p) => (j, r, t, e, p),
        };
        match event.as_str() {
            "phx_reply" => {
                if topic == "phoenix"
                    && msg_ref
                        .as_ref()
                        .is_some_and(|value| self.heartbeat_ref.as_ref() == Some(value))
                {
                    self.heartbeat_ref = None;
                    return Ok(Classified::Consumed);
                }
                if expected.is_some_and(|(wanted_topic, wanted_join)| {
                    topic != wanted_topic || join_ref.as_deref() != Some(wanted_join)
                }) {
                    return Ok(Classified::Consumed);
                }
                let msg_ref =
                    msg_ref.ok_or_else(|| Error::Protocol("phx_reply has no ref".into()))?;
                let status = payload
                    .get("status")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_owned();
                let response = payload.get("response").cloned().unwrap_or(Value::Null);
                let response = if status == "ok" {
                    Ok(Reply::Json(response))
                } else {
                    Err(Error::Rejected { status, response })
                };
                Ok(Classified::Reply { msg_ref, response })
            }
            "phx_error" => Err(Error::Protocol(format!("channel errored: {payload}"))),
            "phx_close" => Err(Error::Closed),
            _ => {
                if self.topic.as_deref().is_some_and(|joined| joined != topic) {
                    return Ok(Classified::Consumed);
                }
                Ok(Classified::Broadcast(Broadcast { event, payload }))
            }
        }
    }

    async fn await_reply(&mut self, wanted: &str, topic: &str, join: &str) -> Result<Reply, Error> {
        let deadline = Instant::now() + REPLY_TIMEOUT;
        loop {
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return Err(Error::Timeout("Phoenix reply"));
            }
            let frame = timeout(remaining, self.read_frame())
                .await
                .map_err(|_| Error::Timeout("Phoenix reply"))??;
            match self.classify(frame, Some((topic, join)))? {
                Classified::Reply { msg_ref, response } if msg_ref == wanted => return response,
                Classified::Broadcast(message) => {
                    if self.pending.len() >= 1024 {
                        return Err(Error::Protocol("pending broadcast limit".into()));
                    }
                    self.pending.push_back(message);
                }
                Classified::Reply { .. } | Classified::Consumed => {}
            }
        }
    }

    /// Join one channel topic. A client intentionally owns exactly one topic.
    pub async fn join(&mut self, topic: &str, params: Value) -> Result<Value, Error> {
        if self.topic.is_some() {
            return Err(Error::Protocol("client has already joined a topic".into()));
        }
        let msg_ref = self.take_ref();
        self.send_frame(Some(&msg_ref), &msg_ref, topic, "phx_join", params)
            .await?;
        let response = self.await_reply(&msg_ref, topic, &msg_ref).await?.json()?;
        self.topic = Some(topic.to_owned());
        self.join_ref = Some(msg_ref);
        Ok(response)
    }

    /// Push an event and return the channel's response.
    pub async fn push(&mut self, event: &str, payload: Value) -> Result<Value, Error> {
        self.control(event, payload).await?.json()
    }

    pub(crate) async fn control(&mut self, event: &str, payload: Value) -> Result<Reply, Error> {
        let topic = self
            .topic
            .clone()
            .ok_or_else(|| Error::Protocol("push before join".into()))?;
        let join_ref = self
            .join_ref
            .clone()
            .ok_or_else(|| Error::Protocol("missing join ref".into()))?;
        let msg_ref = self.take_ref();
        self.send_frame(Some(&join_ref), &msg_ref, &topic, event, payload)
            .await?;
        self.await_reply(&msg_ref, &topic, &join_ref).await
    }

    #[cfg(feature = "private-game")]
    pub(crate) async fn push_bytes(&mut self, event: &str, data: &[u8]) -> Result<Value, Error> {
        let msg_ref = self.take_ref();
        let topic = self
            .topic
            .as_deref()
            .ok_or_else(|| Error::Protocol("push before join".into()))?;
        let join_ref = self
            .join_ref
            .as_deref()
            .ok_or_else(|| Error::Protocol("missing join ref".into()))?;
        let fields = [join_ref, &msg_ref, topic, event];
        let mut bytes = vec![0];
        for field in fields {
            bytes.push(
                u8::try_from(field.len())
                    .map_err(|_| Error::Protocol("oversized Phoenix field".into()))?,
            );
        }
        for field in fields {
            bytes.extend_from_slice(field.as_bytes());
        }
        bytes.extend_from_slice(data);
        self.transport.send_binary(bytes).await?;
        self.last_send = Instant::now();
        let topic = topic.to_owned();
        let join_ref = join_ref.to_owned();
        self.await_reply(&msg_ref, &topic, &join_ref).await?.json()
    }

    /// Wait for the next channel broadcast, maintaining socket heartbeats.
    pub async fn next_broadcast(&mut self, wait: Duration) -> Result<Option<Broadcast>, Error> {
        if let Some(message) = self.pending.pop_front() {
            return Ok(Some(message));
        }
        let deadline = Instant::now() + wait;
        loop {
            if self.heartbeat_ref.is_none() && self.last_send.elapsed() >= HEARTBEAT_AFTER {
                let msg_ref = self.take_ref();
                self.send_frame(None, &msg_ref, "phoenix", "heartbeat", json!({}))
                    .await?;
                self.heartbeat_ref = Some(msg_ref);
            }
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return Ok(None);
            }
            let heartbeat_wait = HEARTBEAT_AFTER.saturating_sub(self.last_send.elapsed());
            let slice = remaining.min(heartbeat_wait.max(Duration::from_millis(50)));
            match timeout(slice, self.read_frame()).await {
                Err(_) => {}
                Ok(frame) => match self.classify(frame?, None)? {
                    Classified::Broadcast(message) => return Ok(Some(message)),
                    Classified::Reply { .. } | Classified::Consumed => {}
                },
            }
        }
    }

    /// Leave the joined channel and close the WebSocket, best effort.
    pub async fn leave(&mut self) {
        if let (Some(topic), Some(join_ref)) = (self.topic.clone(), self.join_ref.clone()) {
            let msg_ref = self.take_ref();
            let _ = self
                .send_frame(Some(&join_ref), &msg_ref, &topic, "phx_leave", json!({}))
                .await;
        }
        let _ = self.transport.close().await;
    }
}

enum Classified {
    Reply {
        msg_ref: String,
        response: Result<Reply, Error>,
    },
    Broadcast(Broadcast),
    Consumed,
}

fn take_string(value: Value, name: &str) -> Result<String, Error> {
    value
        .as_str()
        .map(str::to_owned)
        .ok_or_else(|| Error::Protocol(format!("frame {name} is not a string")))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        collections::VecDeque,
        sync::{Arc, Mutex},
    };

    struct MockTransport {
        sent: Arc<Mutex<Vec<String>>>,
        received: VecDeque<String>,
    }

    impl TextTransport for MockTransport {
        async fn send_text(&mut self, text: String) -> Result<(), Error> {
            self.sent.lock().unwrap().push(text);
            Ok(())
        }
        async fn recv_text(&mut self) -> Result<Option<String>, Error> {
            Ok(self.received.pop_front())
        }
        async fn close(&mut self) -> Result<(), Error> {
            Ok(())
        }
    }

    fn frame(value: Value) -> String {
        serde_json::to_string(&value).unwrap()
    }

    #[tokio::test]
    async fn joins_with_v2_frame_and_returns_response() {
        let sent = Arc::new(Mutex::new(Vec::new()));
        let transport = MockTransport {
            sent: Arc::clone(&sent),
            received: [frame(json!(["1", "1", "game:s", "phx_reply", {
                "status": "ok", "response": {"role": "hacker", "game": "idaptik"}
            }]))]
            .into(),
        };
        let mut client = PhoenixClient::new(transport);
        let reply = client
            .join("game:s", json!({"role": "hacker", "game": "idaptik"}))
            .await
            .unwrap();
        assert_eq!(reply["role"], "hacker");
        assert_eq!(
            serde_json::from_str::<Value>(&sent.lock().unwrap()[0]).unwrap(),
            json!(["1", "1", "game:s", "phx_join", {"role": "hacker", "game": "idaptik"}])
        );
    }

    #[tokio::test]
    async fn buffers_broadcast_that_precedes_reply() {
        let sent = Arc::new(Mutex::new(Vec::new()));
        let transport = MockTransport {
            sent,
            received: [
                frame(json!(["1", null, "game:s", "peer_joined", {"role": "infiltrator"}])),
                frame(json!(["1", "1", "game:s", "phx_reply", {"status": "ok", "response": {}}])),
            ]
            .into(),
        };
        let mut client = PhoenixClient::new(transport);
        client.join("game:s", json!({})).await.unwrap();
        assert_eq!(
            client
                .next_broadcast(Duration::ZERO)
                .await
                .unwrap()
                .unwrap(),
            Broadcast {
                event: "peer_joined".into(),
                payload: json!({"role": "infiltrator"}),
            }
        );
    }

    #[tokio::test]
    async fn refuses_to_credit_foreign_topic_or_join_reference() {
        let reply = |join: &str, topic: &str, accepted: bool| {
            frame(json!([join, "1", topic, "phx_reply",
            {"status": "ok", "response":{"accepted":accepted}}]))
        };
        let transport = MockTransport {
            sent: Arc::new(Mutex::new(Vec::new())),
            received: [
                reply("1", "game:other", false),
                reply("0", "game:s", false),
                reply("1", "game:s", true),
            ]
            .into(),
        };
        let response = PhoenixClient::new(transport)
            .join("game:s", json!({}))
            .await
            .unwrap();
        assert_eq!(response["accepted"], true);
    }

    #[tokio::test]
    async fn exposes_channel_rejection() {
        let transport = MockTransport {
            sent: Arc::new(Mutex::new(Vec::new())),
            received: [frame(json!(["1", "1", "game:s", "phx_reply", {
                "status": "error", "response": {"reason": "unknown game"}
            }]))]
            .into(),
        };
        let mut client = PhoenixClient::new(transport);
        let error = client.join("game:s", json!({})).await.unwrap_err();
        assert!(matches!(error, Error::Rejected { .. }));
        assert!(error.to_string().contains("unknown game"));
    }
}
