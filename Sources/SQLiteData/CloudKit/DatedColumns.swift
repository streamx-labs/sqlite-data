#if canImport(CloudKit)
  import CloudKit
  import ConcurrencyExtras

  let nextEngineDatedColumns = LockIsolated<[String: [String: String]]>([:])

  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  extension SyncEngine {
    /// StreamX fork: columns that only mean something with the date of their last change, by table:
    /// `[table: [column: date column]]`. Setting the same value again moves only the date, so a merge
    /// takes both from the side whose change of the date wins. The next `SyncEngine` created takes
    /// them for its whole life.
    public static func setNextEngineDatedColumns(_ columns: [String: [String: String]]) {
      nextEngineDatedColumns.setValue(columns)
    }

    /// Replaces this engine's dated columns (tests).
    package func setDatedColumns(_ columns: [String: [String: String]]) {
      datedColumns.setValue(columns)
    }

    /// Whether a save of the record is queued, being tried again, or kept because the database is full.
    func isSaveWaiting(_ recordID: CKRecord.ID) -> Bool {
      let isQueued = syncEngines.withValue { engines in
        [engines.private, engines.shared].contains {
          $0?.state.pendingRecordZoneChanges.contains(.saveRecord(recordID)) == true
        }
      }
      return isQueued || isSaveRefused(recordID)
    }
  }
#endif
