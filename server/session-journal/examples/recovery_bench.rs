// SPDX-License-Identifier: MPL-2.0
//! Reopen committed rows after the writer exits without running destructors.
use redb::{Database, ReadableTable, ReadableTableMetadata, TableDefinition};
use std::time::Instant;
const ROWS: TableDefinition<u64, &[u8]> = TableDefinition::new("rows");
fn main() {
    let a: Vec<_> = std::env::args().collect();
    let t = Instant::now();
    let db = Database::create(&a[2]).unwrap();
    if a[1] == "read" {
        use redb::ReadableDatabase;
        let tx = db.begin_read().unwrap();
        let table = tx.open_table(ROWS).unwrap();
        assert_eq!(table.len().unwrap(), 256);
        for i in 0..256 {
            assert_eq!(table.get(i).unwrap().unwrap().value(), &[65; 1024]);
        }
    } else {
        for i in 0..256 {
            let tx = db.begin_write().unwrap();
            {
                tx.open_table(ROWS)
                    .unwrap()
                    .insert(i, &[65u8; 1024][..])
                    .unwrap();
            }
            tx.commit().unwrap();
        }
    }
    println!("redb {} {} us", a[1], t.elapsed().as_micros());
    std::process::exit(0);
}
