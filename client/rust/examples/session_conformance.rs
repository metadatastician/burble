// SPDX-License-Identifier: MPL-2.0
//! Two independent TLS identities and a local fault injected after the server
//! sends the append reply. The shell harness kills and restarts the real host.
use burble_client::{
    Error, PhoenixClient, TextTransport, TransportFrame, WebSocketTransport, private_game::Invite,
    session::Session,
};
use serde_json::{Value, json};
use std::{
    error::Error as StdError,
    fs,
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};
type Result<T> = std::result::Result<T, Box<dyn StdError>>;

struct Fault {
    socket: WebSocketTransport,
    lose_ack: Arc<AtomicBool>,
}
impl TextTransport for Fault {
    async fn send_text(&mut self, data: String) -> std::result::Result<(), Error> {
        self.socket.send_text(data).await
    }
    async fn recv_text(&mut self) -> std::result::Result<Option<String>, Error> {
        self.socket.recv_text().await
    }
    async fn send_binary(&mut self, data: Vec<u8>) -> std::result::Result<(), Error> {
        self.socket.send_binary(data).await
    }
    async fn recv_frame(&mut self) -> std::result::Result<Option<TransportFrame>, Error> {
        let frame = self.socket.recv_frame().await?;
        if self.lose_ack.swap(false, Ordering::SeqCst) {
            return Err(Error::Closed);
        }
        Ok(frame)
    }
    async fn close(&mut self) -> std::result::Result<(), Error> {
        self.socket.close().await
    }
}

fn invite(dir: &Path, generation: &str, role: &str) -> Result<Invite> {
    Ok(serde_json::from_slice(&fs::read(
        dir.join(generation).join(format!("{role}.json")),
    )?)?)
}

async fn socket(dir: &Path, grant: &Invite, identity: &str) -> Result<Fault> {
    let endpoint = std::env::var("PRIVATE_TEST_ENDPOINT")?;
    let socket = grant
        .connect(
            &endpoint,
            &fs::read(dir.join("ca.pem"))?,
            &fs::read(dir.join(format!("{identity}.pem")))?,
            &fs::read(dir.join(format!("{identity}.key")))?,
        )
        .await?;
    Ok(Fault {
        socket,
        lose_ack: Arc::new(AtomicBool::new(false)),
    })
}

fn refused<T>(result: std::result::Result<T, Error>, reason: &str) -> Result<()> {
    match result {
        Err(Error::Rejected { response, .. }) if response["reason"] == reason => Ok(()),
        _ => Err(format!("expected server refusal {reason}").into()),
    }
}

fn body() -> Value {
    json!({"event":"fixture","data":"x".repeat(20_000)})
}

#[tokio::main]
async fn main() -> Result<()> {
    let args: Vec<_> = std::env::args().collect();
    let dir = Path::new(&args[1]);
    let generation = &args[2];
    if generation == "generic" {
        let a = invite(dir, generation, "editor")?;
        let b = invite(dir, generation, "reader")?;
        let (mut editor, _) = Session::join(
            PhoenixClient::new(socket(dir, &a, "infiltrator").await?),
            &a,
            None,
        )
        .await?;
        let (mut reader, _) = Session::join(
            PhoenixClient::new(socket(dir, &b, "hacker").await?),
            &b,
            None,
        )
        .await?;
        let note = json!({"type":"review.note", "text":"Ready for review"});
        let receipt = editor.publish(1, "message", &note).await?;
        let record = reader
            .replay(0)
            .await?
            .ok_or("missing generic review note")?;
        assert_eq!(record.sender, "editor");
        assert_eq!(record.message.payload, note);
        assert_eq!(record.position.offset, receipt.offset);
        reader.delivered(record.position).await?;
        reader.applied(record.position).await?;
        println!(
            "PASS: two certificate-bound seats exchanged application data without a game profile"
        );
        return Ok(());
    }
    let a = invite(dir, generation, "infiltrator")?;
    let b = invite(dir, generation, "hacker")?;
    let socket_a = socket(dir, &a, "infiltrator").await?;
    let lost = socket_a.lose_ack.clone();
    if generation == "first" {
        let mut wrong = PhoenixClient::new(socket(dir, &a, "infiltrator").await?);
        for (protocol, format) in [("0.8", "unsupported"), ("unsupported", "msgpack-v1")] {
            let params = json!({"protocol":protocol,"tier":"private-journal-v1","binary_format":format,
                "game":a.game,"role":a.role,"epoch":a.epoch,"ticket":"unused"});
            refused(
                wrong.join("session:fixture", params).await,
                "unsupported_session_profile",
            )?;
        }
        refused(
            Session::join(
                PhoenixClient::new(socket(dir, &a, "hacker").await?),
                &a,
                None,
            )
            .await,
            "scope_mismatch",
        )?;
        let mut bad: Value =
            serde_json::from_slice(&fs::read(dir.join("first/infiltrator.json"))?)?;
        bad["ticket"] = json!("invalid");
        let bad: Invite = serde_json::from_value(bad)?;
        refused(
            Session::join(
                PhoenixClient::new(socket(dir, &bad, "infiltrator").await?),
                &bad,
                None,
            )
            .await,
            "invalid_ticket",
        )?;
        let other = socket(dir, &a, "infiltrator").await?;
        let (one, two) = tokio::join!(
            Session::join(PhoenixClient::new(socket_a), &a, None),
            Session::join(PhoenixClient::new(other), &a, None)
        );
        let (mut owner, claim, drop_ack) = match (one, two) {
            (Ok((session, claim)), denial) => {
                refused(denial, "ticket_consumed")?;
                (session, claim, lost)
            }
            (denial, Ok((_session, claim))) => {
                refused(denial, "ticket_consumed")?;
                let replacement = socket(dir, &a, "infiltrator").await?;
                let flag = replacement.lose_ack.clone();
                let (s, c) = Session::join(
                    PhoenixClient::new(replacement),
                    &a,
                    Some(&claim.rejoin_token),
                )
                .await?;
                (s, c, flag)
            }
            (Err(first), Err(second)) => {
                return Err(format!("both seat claims failed: {first}; {second}").into());
            }
        };
        let (mut peer, _) = Session::join(
            PhoenixClient::new(socket(dir, &b, "hacker").await?),
            &b,
            None,
        )
        .await?;
        assert!(peer.replay(0).await?.is_none());
        drop_ack.store(true, Ordering::SeqCst);
        assert!(matches!(
            owner.publish(1, "event", &body()).await,
            Err(Error::Closed)
        ));
        let record = peer
            .replay(0)
            .await?
            .ok_or("missing committed data after ACK loss")?;
        assert_eq!(record.message.payload, body());
        refused(peer.applied(record.position).await, "delivery_gap")?;
        let status = owner
            .receipt_status(record.position.offset, "hacker")
            .await?;
        assert!(status.delivered.is_none() && status.applied.is_none());
        peer.delivered(record.position).await?;
        let status = owner
            .receipt_status(record.position.offset, "hacker")
            .await?;
        assert!(status.delivered.is_some() && status.applied.is_none());
        peer.applied(record.position).await?;
        let (mut replacement, _) = Session::join(
            PhoenixClient::new(socket(dir, &a, "infiltrator").await?),
            &a,
            Some(&claim.rejoin_token),
        )
        .await?;
        assert!(owner.publish(2, "event", &body()).await.is_err());
        let again = replacement.publish(1, "event", &body()).await?;
        assert!(again.duplicate && again.offset == record.position.offset);
        assert!(peer.replay(1).await?.is_none());
        println!(
            "PASS: negotiated binary, 20 KiB message, exclusive seats, failed ACK, one durable commit and independently attested delivery/application"
        );
    } else {
        let stale = invite(dir, "first", "infiltrator")?;
        refused(
            Session::join(
                PhoenixClient::new(socket(dir, &stale, "infiltrator").await?),
                &stale,
                None,
            )
            .await,
            "stale_epoch",
        )?;
        let (mut owner, _) = Session::join(PhoenixClient::new(socket_a), &a, None).await?;
        let (mut peer, _) = Session::join(
            PhoenixClient::new(socket(dir, &b, "hacker").await?),
            &b,
            None,
        )
        .await?;
        assert_ne!(stale.epoch, a.epoch);
        assert_eq!((owner.writer_seq, peer.delivered_cursor), (1, 1));
        let recovered = owner.receipt_status(1, "hacker").await?;
        assert_eq!(
            recovered
                .delivered
                .ok_or("lost delivery receipt")?
                .attested_epoch,
            stale.epoch
        );
        assert_eq!(
            recovered
                .applied
                .ok_or("lost application receipt")?
                .attested_epoch,
            stale.epoch
        );
        let again = owner.publish(1, "event", &body()).await?;
        assert!(again.duplicate && again.offset == 1 && again.committed_epoch == stale.epoch);
        refused(
            owner
                .publish(1, "event", &json!({"event":"different"}))
                .await,
            "idempotency_conflict",
        )?;
        refused(owner.publish(3, "event", &body()).await, "sequence_gap")?;
        let row = peer.replay(0).await?.ok_or("record lost on restart")?;
        assert_eq!(row.message.payload, body());
        for seq in 2..=1025 {
            owner
                .publish(seq, "event", &json!({"event":"bounded","n":seq}))
                .await?;
        }
        let next = json!({"event":"after-drain"});
        refused(owner.publish(1026, "event", &next).await, "backpressure")?;
        let next_record = peer.replay(1).await?.ok_or("missing next record")?;
        peer.delivered(next_record.position).await?;
        assert!(!owner.publish(1026, "event", &next).await?.duplicate);
        println!(
            "PASS: SIGKILL recovery, fresh epoch fencing, content-bound idempotent retry, bounded queue and resume after drain"
        );
    }
    Ok(())
}
