use super::{SQLITE_RECOVERY_HEAD_BYTES, SqliteRecoveryWitness, StoreError};
use raiun_control_windows::SqliteRecoveryCheckpoint;

type Head = [u8; SQLITE_RECOVERY_HEAD_BYTES];

impl SqliteRecoveryWitness for SqliteRecoveryCheckpoint {
    fn load_existing(&self, context: &[u8; 32]) -> Result<Head, StoreError> {
        self.load_existing(context)
            .map_err(|error| match error.kind() {
                std::io::ErrorKind::InvalidData | std::io::ErrorKind::NotFound => {
                    StoreError::IncompleteEvidence
                }
                _ => StoreError::Io,
            })
    }

    fn compare_exchange_and_readback(
        &self,
        context: &[u8; 32],
        expected: Option<&Head>,
        next: &Head,
    ) -> Result<Head, StoreError> {
        self.compare_exchange_and_readback(context, expected, next)
            .map_err(|_| StoreError::PublicationUncertain)
    }
}
