// SPDX-License-Identifier: MPL-2.0
use burble_client::{PhoenixClient, WebSocketTransport, private_game::Invite};
use serde_json::{Value, json};
use std::{error::Error, fs, path::Path, time::Duration};
type Result<T> = std::result::Result<T, Box<dyn Error>>;

async fn connect(
    dir: &Path,
    invite: &Invite,
    identity: &str,
    endpoint: &str,
) -> Result<PhoenixClient<WebSocketTransport>> {
    let socket = invite
        .connect(
            endpoint,
            &fs::read(dir.join("ca.pem"))?,
            &fs::read(dir.join(format!("{identity}.pem")))?,
            &fs::read(dir.join(format!("{identity}.key")))?,
        )
        .await?;
    Ok(PhoenixClient::new(socket))
}

#[tokio::main]
async fn main() -> Result<()> {
    let dir = std::env::args_os()
        .nth(1)
        .ok_or("missing fixture directory")?;
    let dir = Path::new(&dir);
    let endpoint = std::env::var("PRIVATE_TEST_ENDPOINT")?;
    let path = dir.join("invites/infiltrator.json");
    let original = fs::read(path)?;
    let a: Invite = serde_json::from_slice(&original)?;
    let ca = fs::read(dir.join("ca.pem"))?;
    let cert = fs::read(dir.join("hacker.pem"))?;
    let key = fs::read(dir.join("hacker.key"))?;
    let enrolled =
        burble_client::private_game::pickup(&endpoint, "idaptik", "hacker", None, &ca, &cert, &key)
            .await?;
    assert!(!enrolled.claimed);
    assert_eq!(enrolled.invite.epoch, a.epoch);
    assert!(
        burble_client::private_game::pickup(
            &endpoint,
            "idaptik",
            "infiltrator",
            None,
            &ca,
            &cert,
            &key
        )
        .await
        .is_err()
    );
    let b = enrolled.invite;
    let mut other_cert = connect(dir, &a, "hacker", &endpoint).await?;
    assert!(a.claim(&mut other_cert, None).await.is_err());

    let mut bad: Value = serde_json::from_slice(&original)?;
    bad["ticket"] = json!("invalid");
    let bad: Invite = serde_json::from_value(bad)?;
    let mut client = connect(dir, &bad, "infiltrator", &endpoint).await?;
    assert!(bad.claim(&mut client, None).await.is_err());

    let mut first = connect(dir, &a, "infiltrator", &endpoint).await?;
    let mut second = connect(dir, &a, "infiltrator", &endpoint).await?;
    let (left, right) = tokio::join!(a.claim(&mut first, None), a.claim(&mut second, None));
    let (mut active, claim) = match (left, right) {
        (Ok(c), Err(_)) => (first, c),
        (Err(_), Ok(c)) => (second, c),
        _ => return Err("expected one exclusive seat".into()),
    };
    assert_eq!(claim.last_seq, None);
    let mut peer = connect(dir, &b, "hacker", &endpoint).await?;
    b.claim(&mut peer, None).await?;
    assert!(
        burble_client::private_game::pickup(
            &endpoint,
            "idaptik",
            "hacker",
            Some(&b.session_id),
            &ca,
            &cert,
            &key
        )
        .await?
        .claimed
    );
    let reply = active
        .push("command", json!({"cmd":"Jump", "seq":1, "at":1}))
        .await?;
    assert_eq!(reply["evidence"], "accepted");
    assert_eq!(reply["epoch"], a.epoch);
    let received = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let msg = peer
                .next_broadcast(Duration::from_secs(2))
                .await?
                .ok_or("missing command")?;
            if msg.event == "command" {
                return Result::Ok(msg.payload);
            }
        }
    })
    .await??;
    assert_eq!(received["cmd"], "Jump");
    let mut replacement = connect(dir, &a, "infiltrator", &endpoint).await?;
    let rotated = a.claim(&mut replacement, Some(&claim.rejoin_token)).await?;
    assert_ne!(rotated.rejoin_token, claim.rejoin_token);
    assert_eq!(rotated.last_seq, Some(1));
    assert!(
        active
            .push("command", json!({"cmd":"Jump","seq":2}))
            .await
            .is_err()
    );
    let duplicate = replacement
        .push("command", json!({"cmd":"Jump","seq":1}))
        .await?;
    assert_eq!(duplicate["relayed"], false);
    println!(
        "PASS: mutual TLS, certificate-bound exclusive seats, command delivery, rejoin and fencing"
    );
    Ok(())
}
