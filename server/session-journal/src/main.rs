// SPDX-License-Identifier: MPL-2.0
//! Local port for the private session journal. The BEAM owns session semantics.
//! One redb transaction commits all indexes and the record before the reply.
use redb::{Database, ReadableDatabase, ReadableTable, TableDefinition};
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::error::Error;
use std::io::{self, Read, Write};
use std::path::PathBuf;

const TABLE: TableDefinition<&str, &[u8]> = TableDefinition::new("burble_session_08");
const LIMIT: usize = 256 * 1024;

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
enum Request {
    Get { key: String },
    Commit { values: BTreeMap<String, Value> },
}

fn perform(db: &Database, request: Request) -> Result<Value, Box<dyn Error>> {
    match request {
        Request::Get { key } => {
            let tx = db.begin_read()?;
            let table = tx.open_table(TABLE)?;
            match table.get(key.as_str())? {
                Some(bytes) => Ok(serde_json::from_slice(bytes.value())?),
                None => Ok(Value::Null),
            }
        }
        Request::Commit { values } => {
            let tx = db.begin_write()?;
            {
                let mut table = tx.open_table(TABLE)?;
                for (key, value) in values {
                    table.insert(key.as_str(), serde_json::to_vec(&value)?.as_slice())?;
                }
            }
            // redb's default durability is Immediate.
            tx.commit()?;
            Ok(Value::Bool(true))
        }
    }
}

fn reply(output: &mut impl Write, value: &Value) -> Result<(), Box<dyn Error>> {
    let bytes = serde_json::to_vec(value)?;
    if bytes.len() > LIMIT {
        return Err("oversized journal reply".into());
    }
    output.write_all(&(bytes.len() as u32).to_be_bytes())?;
    output.write_all(&bytes)?;
    output.flush()?;
    Ok(())
}

fn main() -> Result<(), Box<dyn Error>> {
    let path = PathBuf::from(std::env::args_os().nth(1).ok_or("missing journal path")?);
    let db = Database::create(path)?;
    let tx = db.begin_write()?;
    tx.open_table(TABLE)?;
    tx.commit()?;
    let mut input = io::stdin().lock();
    let mut output = io::stdout().lock();
    reply(&mut output, &json!({"ready": 1}))?;
    loop {
        let mut size = [0; 4];
        if input.read(&mut size[..1])? == 0 {
            return Ok(());
        }
        input.read_exact(&mut size[1..])?;
        let size = u32::from_be_bytes(size) as usize;
        if size > LIMIT {
            return Err("oversized journal request".into());
        }
        let mut bytes = vec![0; size];
        input.read_exact(&mut bytes)?;
        let result = perform(&db, serde_json::from_slice(&bytes)?)?;
        reply(&mut output, &result)?;
    }
}
