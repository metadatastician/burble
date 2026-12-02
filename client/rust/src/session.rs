// SPDX-License-Identifier: MPL-2.0
//! Negotiated, certificate-bound 0.8 sessions. The journal's ordinals and
//! per-reader cursors are independent of application clocks and snapshots.
use crate::{Broadcast, Error, PhoenixClient, TextTransport, phoenix::Reply, private_game::Invite};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

pub const PROTOCOL: &str = "0.8";
const TIER: &str = "private-journal-v1";
const FORMAT: &str = "msgpack-v1";
const MAX_PAYLOAD: usize = 32_768;

fn invalid(message: &str) -> Error {
    Error::Protocol(message.to_owned())
}

pub struct Session<T: TextTransport> {
    client: PhoenixClient<T>,
    id: String,
    epoch: String,
    role: String,
    participant: String,
    pub writer_seq: u64,
    pub delivered_cursor: u64,
}

/// Returned only after a recoverable commit. Contains no assertion by a recipient.
#[derive(Serialize, Deserialize, Debug)]
pub struct Durable {
    pub session_id: String,
    pub epoch: String,
    pub writer: String,
    pub writer_seq: u64,
    pub sha256: String,
    pub offset: u64,
    pub committed_epoch: String,
    pub duplicate: bool,
}

#[derive(Clone, Copy, Debug)]
pub struct Position {
    pub cursor: u64,
    pub offset: u64,
}

#[derive(Serialize, Deserialize, Debug, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Stage {
    Delivered,
    Applied,
}

#[derive(Serialize, Deserialize, Debug)]
pub struct ParticipantReceipt {
    pub evidence: Stage,
    pub issuer: String,
    pub session_id: String,
    pub participant_id: String,
    pub role: String,
    pub attested_epoch: String,
    pub cursor: u64,
    pub offset: u64,
}

#[derive(Deserialize, Debug)]
pub struct ReceiptStatus {
    pub delivered: Option<ParticipantReceipt>,
    pub applied: Option<ParticipantReceipt>,
}

pub struct Record {
    pub position: Position,
    pub sender: String,
    pub message: Broadcast,
}

#[derive(Deserialize)]
struct WireRecord {
    cursor: u64,
    offset: u64,
    writer: String,
    writer_seq: u64,
    sha256: String,
    #[serde(with = "serde_bytes")]
    body: Vec<u8>,
}

impl<T: TextTransport> Session<T> {
    pub async fn join(
        mut client: PhoenixClient<T>,
        invite: &Invite,
        previous: Option<&str>,
    ) -> Result<(Self, crate::private_game::Claim), Error> {
        if invite.protocol != PROTOCOL
            || invite.binary_format.as_deref() != Some(FORMAT)
            || invite.tier.as_deref() != Some(TIER)
            || !matches!(invite.capacity, Some(1..=16))
            || !matches!(invite.roster_revision, Some(1..))
        {
            return Err(invalid("unsupported session invitation capabilities"));
        }
        let mut params = json!({"protocol":PROTOCOL,"binary_format":FORMAT,"tier":TIER,
            "game":invite.game, "role":invite.role, "epoch":invite.epoch});
        if let Some(token) = previous {
            params["rejoin_token"] = json!(token);
        } else {
            params["ticket"] = json!(invite.ticket);
        }
        let r = client
            .join(&format!("session:{}", invite.session_id), params)
            .await?;
        if r["protocol"] != PROTOCOL
            || r["binary_format"] != FORMAT
            || r["tier"] != TIER
            || r["session_id"] != invite.session_id
            || r["role"] != invite.role
            || r["game"] != invite.game
            || r["participant_id"] != invite.participant_id
            || r["epoch"] != invite.epoch
            || r["capacity"].as_u64() != invite.capacity
            || r["roster_revision"].as_u64() != invite.roster_revision
            || r["limits"]["max_payload_bytes"] != MAX_PAYLOAD as u64
            || r["limits"]["max_pending"] != 1024
            || r["limits"]["max_records"] != 262_144
            || r["limits"]["max_session_bytes"] != 67_108_864
            || r["evidence"] != "accepted"
            || r["issuer"] != "burble-admission"
        {
            return Err(invalid("inconsistent session admission receipt"));
        }
        let number = |name: &str| {
            r[name]
                .as_u64()
                .ok_or_else(|| invalid("invalid session position"))
        };
        let rejoin_token = r["rejoin_token"]
            .as_str()
            .filter(|s| !s.is_empty())
            .ok_or_else(|| invalid("missing rejoin credential"))?
            .to_owned();
        let last_seq = match r.get("last_seq") {
            Some(Value::Null) => None,
            Some(n) => Some(
                n.as_u64()
                    .ok_or_else(|| invalid("invalid relay command position"))?,
            ),
            None => return Err(invalid("missing relay command position")),
        };
        Ok((
            Self {
                client,
                id: invite.session_id.clone(),
                epoch: invite.epoch.clone(),
                role: invite.role.clone(),
                participant: invite.participant_id.clone(),
                writer_seq: number("writer_seq")?,
                delivered_cursor: number("delivered_cursor")?,
            },
            crate::private_game::Claim {
                rejoin_token,
                last_seq,
            },
        ))
    }

    /// Keep the sequence and exact input for a retry after an uncertain ACK.
    pub async fn publish(
        &mut self,
        seq: u64,
        event: &str,
        payload: &Value,
    ) -> Result<Durable, Error> {
        let body =
            rmp_serde::to_vec_named(&json!({"writer_seq":seq, "event":event, "payload":payload}))
                .map_err(|_| invalid("invalid MessagePack payload"))?;
        if body.len() > MAX_PAYLOAD {
            return Err(invalid("session payload exceeds the negotiated limit"));
        }
        let r = self.client.push_bytes("append", &body).await?;
        if r["protocol"] != PROTOCOL
            || r["evidence"] != "durable"
            || r["issuer"] != "session-journal"
            || r["session_id"] != self.id
            || r["epoch"] != self.epoch
            || r["writer"] != self.role
            || r["writer_seq"] != seq
            || r["sha256"] != format!("{:x}", Sha256::digest(&body))
        {
            return Err(invalid(
                "journal did not confirm these bytes and writer sequence",
            ));
        }
        let receipt: Durable = serde_json::from_value(r)?;
        if receipt.offset == 0
            || receipt.committed_epoch.is_empty()
            || (!receipt.duplicate && receipt.committed_epoch != self.epoch)
        {
            return Err(invalid("invalid durable position or epoch"));
        }
        self.writer_seq = self.writer_seq.max(seq);
        Ok(receipt)
    }

    /// Read one peer record after a caller-supplied inbox cursor, including across restart.
    pub async fn replay(&mut self, after: u64) -> Result<Option<Record>, Error> {
        let bytes = match self.client.control("next", json!({"after":after})).await? {
            Reply::Json(v) if v["empty"] == true => return Ok(None),
            Reply::Binary(bytes) => bytes,
            _ => return Err(invalid("expected a binary replay record")),
        };
        let row: WireRecord =
            rmp_serde::from_slice(&bytes).map_err(|_| invalid("invalid binary replay record"))?;
        if after.checked_add(1) != Some(row.cursor)
            || row.offset == 0
            || row.writer.is_empty()
            || row.writer == self.role
            || row.body.len() > MAX_PAYLOAD
            || row.sha256 != format!("{:x}", Sha256::digest(&row.body))
        {
            return Err(invalid("inconsistent journal replay record"));
        }
        let wire: Value =
            rmp_serde::from_slice(&row.body).map_err(|_| invalid("invalid application record"))?;
        let event = wire["event"]
            .as_str()
            .ok_or_else(|| invalid("missing application event"))?;
        if row.writer_seq == 0
            || wire["writer_seq"] != row.writer_seq
            || !wire["payload"].is_object()
        {
            return Err(invalid("inconsistent replay payload"));
        }
        Ok(Some(Record {
            position: Position {
                cursor: row.cursor,
                offset: row.offset,
            },
            sender: row.writer,
            message: Broadcast {
                event: event.to_owned(),
                payload: wire["payload"].clone(),
            },
        }))
    }

    pub async fn delivered(&mut self, position: Position) -> Result<ParticipantReceipt, Error> {
        let receipt = self.ack("delivered", position).await?;
        self.delivered_cursor = self.delivered_cursor.max(position.cursor);
        Ok(receipt)
    }

    /// Called by the application only after it has applied this record.
    pub async fn applied(&mut self, position: Position) -> Result<ParticipantReceipt, Error> {
        self.ack("applied", position).await
    }

    async fn ack(&mut self, evidence: &str, p: Position) -> Result<ParticipantReceipt, Error> {
        let r = self
            .client
            .push(
                "receipt",
                json!({"evidence":evidence,"offset":p.offset,"cursor":p.cursor}),
            )
            .await?;
        if r["evidence"] != evidence
            || r["issuer"] != "participant"
            || r["participant_id"] != self.participant
            || r["session_id"] != self.id
            || r["epoch"] != self.epoch
            || r["role"] != self.role
            || r["offset"] != p.offset
            || r["attested_epoch"].as_str().is_none_or(str::is_empty)
            || r["cursor"] != p.cursor
        {
            return Err(invalid("inconsistent participant receipt"));
        }
        Ok(serde_json::from_value(r)?)
    }

    /// Read the recipient's recorded assertions for one of this writer's own records.
    pub async fn receipt_status(
        &mut self,
        offset: u64,
        recipient: &str,
    ) -> Result<ReceiptStatus, Error> {
        let r = self
            .client
            .push(
                "receipt_status",
                json!({"offset":offset,"recipient":recipient}),
            )
            .await?;
        if r["protocol"] != PROTOCOL
            || r["issuer"] != "session-journal"
            || r["session_id"] != self.id
            || r["epoch"] != self.epoch
            || r["writer"] != self.role
            || r["offset"] != offset
            || r["recipient"] != recipient
            || r.get("applied").is_none()
            || r.get("delivered").is_none()
        {
            return Err(invalid("inconsistent receipt status"));
        }
        let subject = r["participant_id"]
            .as_str()
            .filter(|s| !s.is_empty())
            .ok_or_else(|| invalid("missing recipient"))?
            .to_owned();
        let status: ReceiptStatus = serde_json::from_value(r)?;
        for (stage, attestation) in [
            (Stage::Delivered, &status.delivered),
            (Stage::Applied, &status.applied),
        ] {
            if attestation.as_ref().is_some_and(|a| {
                a.evidence != stage
                    || a.issuer != "participant"
                    || a.participant_id != subject
                    || a.role != recipient
                    || a.session_id != self.id
                    || a.attested_epoch.is_empty()
                    || a.offset != offset
                    || a.cursor == 0
            }) {
                return Err(invalid("inconsistent recorded participant attestation"));
            }
        }
        if status.applied.as_ref().is_some_and(|a| {
            !status
                .delivered
                .as_ref()
                .is_some_and(|d| d.cursor == a.cursor)
        }) {
            return Err(invalid("application receipt lacks matching delivery"));
        }
        Ok(status)
    }

    pub async fn leave(&mut self) {
        self.client.leave().await;
    }
}
