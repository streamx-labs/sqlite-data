#if canImport(CloudKit)
  import CloudKit
  import ConcurrencyExtras
  import SQLiteData
  import Testing
  import TestLocals

  extension BaseCloudKitTests {
    /// StreamX fork: the saves a full database refuses are kept and sent again. The delegate hears
    /// once that it is full, and once that none of them is left.
    @MainActor
    final class QuotaExceededTests: BaseCloudKitTests, @unchecked Sendable {
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(.taskLocal($quota, 1), .taskLocal($syncEngineDelegate, QuotaExceededDelegate()))
      func anEditThatStillFitsLeavesTheRefusedSavesWaiting() async throws {
        try await seed(1)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        try await seed(2)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        #expect(reported == [.init(quotaExceeded: true, scope: .private)])

        try await rename(1, to: "Edited")
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        #expect(title(1) == "Edited")
        try #expect(waitingChanges() == [.saveRecord(RemindersList.recordID(for: 2))])
        #expect(syncEngine.pendingPrivateRecordZoneChanges.isEmpty)
        #expect(reported == [.init(quotaExceeded: true, scope: .private)])

        setQuota(2)
        try await syncEngine.sendChanges()

        #expect(title(2) == "List 2")
        #expect(
          reported == [
            .init(quotaExceeded: true, scope: .private),
            .init(quotaExceeded: false, scope: .private),
          ]
        )
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(.taskLocal($quota, 0), .taskLocal($syncEngineDelegate, QuotaExceededDelegate()))
      func aRefusedSaveGoingThroughSendsTheOthers() async throws {
        try await seed(1, 2)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        setQuota(2)
        try await rename(1, to: "Edited")
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        #expect(reported == [.init(quotaExceeded: true, scope: .private)])
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        #expect(title(1) == "Edited")
        #expect(title(2) == "List 2")
        #expect(
          reported == [
            .init(quotaExceeded: true, scope: .private),
            .init(quotaExceeded: false, scope: .private),
          ]
        )
      }

      /// The other list's save conflicts with the server's copy and is queued again: it may still be refused.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(.taskLocal($quota, 1), .taskLocal($syncEngineDelegate, QuotaExceededDelegate()))
      func itEndsOnlyWithTheLastSave() async throws {
        try await seed(1)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        try await seed(2)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        setQuota(2)
        let server = try container.privateCloudDatabase.record(for: RemindersList.recordID(for: 1))
        server.setValue("Server", forKey: "title", at: now)
        _ = try syncEngine.modifyRecords(scope: .private, saving: [server])
        try await rename(1, to: "Edited")
        try await syncEngine.sendChanges()

        #expect(title(2) == "List 2")
        #expect(syncEngine.pendingPrivateRecordZoneChanges == [.saveRecord(RemindersList.recordID(for: 1))])
        #expect(reported == [.init(quotaExceeded: true, scope: .private)])

        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        #expect(
          reported == [
            .init(quotaExceeded: true, scope: .private),
            .init(quotaExceeded: false, scope: .private),
          ]
        )
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(.taskLocal($quota, 0), .taskLocal($syncEngineDelegate, QuotaExceededDelegate()))
      func aSaveRefusedAgainWaitsOnce() async throws {
        try await seed(1)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        try await rename(1, to: "Edited")
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        try #expect(waitingChanges() == [.saveRecord(RemindersList.recordID(for: 1))])
        #expect(reported == [.init(quotaExceeded: true, scope: .private)])

        setQuota(1)
        try await syncEngine.sendChanges()
        #expect(title(1) == "Edited")
      }

      /// Queued again, the save would replace the deletion and bring the record back.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(.taskLocal($quota, 1), .taskLocal($syncEngineDelegate, QuotaExceededDelegate()))
      func aRowDeletedWhileItsSaveWaitsStaysDeleted() async throws {
        try await seed(1)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        try await userDatabase.userWrite { db in
          try RemindersList.find(1).update { $0.title = "Edited" }.execute(db)
          try db.seed { RemindersList(id: 2, title: "List 2") }
        }
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        try #expect(waitingChanges().count == 2)

        // Held, the zone's changes are queued but not sent.
        let isHeld = LockIsolated(true)
        syncEngine.setZoneGuard(
          ZoneGuard(isHeld: { _ in isHeld.value }, zoneDeleted: { _, _, _ in .keepLocal })
        )
        try await userDatabase.userWrite { db in
          try RemindersList.find(1).delete().execute(db)
        }
        try await syncEngine.sendChanges()

        #expect(
          syncEngine.pendingPrivateRecordZoneChanges == [
            .deleteRecord(RemindersList.recordID(for: 1)),
            .saveRecord(RemindersList.recordID(for: 2)),
          ]
        )

        isHeld.setValue(false)
        try await syncEngine.sendChanges()
        #expect(title(1) == nil)
        #expect(title(2) == "List 2")
      }

      /// The metadata still marks it deleted: only the row tells that it is back.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(.taskLocal($quota, 0), .taskLocal($syncEngineDelegate, QuotaExceededDelegate()))
      func aRowAddedAgainIsSentAfterItsDeletion() async throws {
        try await seed(1)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        syncEngine.setZoneGuard(ZoneGuard(isHeld: { _ in true }, zoneDeleted: { _, _, _ in .keepLocal }))
        try await userDatabase.userWrite { db in
          try RemindersList.find(1).delete().execute(db)
        }
        try await seed(1)
        try await syncEngine.sendChanges()

        syncEngine.private.state.assertPendingRecordZoneChanges([
          .deleteRecord(RemindersList.recordID(for: 1)),
          .saveRecord(RemindersList.recordID(for: 1)),
        ])
      }

      /// Nothing is left to save, so the storage being full no longer matters.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(.taskLocal($quota, 0), .taskLocal($syncEngineDelegate, QuotaExceededDelegate()))
      func deletingWhatWasRefusedEndsIt() async throws {
        try await seed(1)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        try await userDatabase.userWrite { db in
          try RemindersList.find(1).delete().execute(db)
        }
        try await syncEngine.sendChanges()

        try #expect(waitingChanges().isEmpty)
        #expect(
          reported == [
            .init(quotaExceeded: true, scope: .private),
            .init(quotaExceeded: false, scope: .private),
          ]
        )
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(.taskLocal($quota, 0), .taskLocal($syncEngineDelegate, QuotaExceededDelegate()))
      func theNextStartSendsWhatWasRefused() async throws {
        try await seed(1)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        syncEngine.stop()
        #expect(
          reported == [
            .init(quotaExceeded: true, scope: .private),
            .init(quotaExceeded: false, scope: .private),
          ]
        )

        setQuota(1)
        try await syncEngine.start()
        try await syncEngine.processPendingDatabaseChanges(scope: .private)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        #expect(title(1) == "List 1")
        #expect(reported.count == 2)
      }

      /// Its last answer can arrive after the stop.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(.taskLocal($quota, 1), .taskLocal($syncEngineDelegate, QuotaExceededDelegate()))
      func whatAStoppedEngineWasRefusedWaitsForTheNextStart() async throws {
        try await seed(1)
        let stopped = syncEngine.private
        syncEngine.stop()
        await syncEngine.handleEvent(
          .sentRecordZoneChanges(
            savedRecords: [],
            failedRecordSaves: [
              (
                record: CKRecord(
                  recordType: RemindersList.tableName,
                  recordID: RemindersList.recordID(for: 1)
                ),
                error: CKError(.quotaExceeded)
              )
            ],
            deletedRecordIDs: [],
            failedRecordDeletes: [:]
          ),
          syncEngine: stopped
        )
        try #expect(waitingChanges() == [.saveRecord(RemindersList.recordID(for: 1))])

        try await syncEngine.start()
        try await syncEngine.processPendingDatabaseChanges(scope: .private)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        #expect(title(1) == "List 1")
        #expect(reported.isEmpty)
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(.taskLocal($syncEngineDelegate, QuotaExceededDelegate()))
      func aFullSharedDatabaseIsReportedOnItsOwn() async throws {
        let externalZone = CKRecordZone(
          zoneID: CKRecordZone.ID(zoneName: "external.zone", ownerName: "external.owner")
        )
        let listRecord = CKRecord(
          recordType: RemindersList.tableName,
          recordID: RemindersList.recordID(for: 1, zoneID: externalZone.zoneID)
        )
        listRecord.setValue(1, forKey: "id", at: now)
        listRecord.setValue("Shared", forKey: "title", at: now)
        let share = CKShare(
          rootRecord: listRecord,
          shareID: CKRecord.ID(
            recordName: "share-\(listRecord.recordID.recordName)",
            zoneID: externalZone.zoneID
          )
        )
        try await syncEngine.modifyRecordZones(scope: .shared, saving: [externalZone]).notify()
        try await syncEngine.modifyRecords(scope: .shared, saving: [listRecord, share]).notify()
        container.sharedCloudDatabase.state.withValue { $0.quota = 2 }

        try await userDatabase.userWrite { db in
          try db.seed { Reminder(id: 1, title: "Get milk", remindersListID: 1) }
        }
        try await syncEngine.processPendingRecordZoneChanges(scope: .shared)
        try await seed(2)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        #expect(title(2) == "List 2")
        #expect(reported == [.init(quotaExceeded: true, scope: .shared)])

        container.sharedCloudDatabase.state.withValue { $0.quota = 3 }
        try await syncEngine.sendChanges()
        #expect(
          reported == [
            .init(quotaExceeded: true, scope: .shared),
            .init(quotaExceeded: false, scope: .shared),
          ]
        )
      }

      private var reported: [QuotaExceededDelegate.State] {
        (syncEngine.delegate as? QuotaExceededDelegate)?.state.value ?? []
      }

      private func waitingChanges() throws -> [CKSyncEngine.PendingRecordZoneChange] {
        try syncEngine.metadatabase.read { db in
          try PendingRecordZoneChange.select(\.pendingRecordZoneChange).fetchAll(db)
        }
      }

      private func setQuota(_ quota: Int) {
        container.privateCloudDatabase.state.withValue { $0.quota = quota }
      }

      private func title(_ id: Int) -> String? {
        let record = try? container.privateCloudDatabase.record(for: RemindersList.recordID(for: id))
        return record?.encryptedValues["title"]
      }

      private func seed(_ ids: Int...) async throws {
        try await userDatabase.userWrite { db in
          try db.seed {
            for id in ids {
              RemindersList(id: id, title: "List \(id)")
            }
          }
        }
      }

      private func rename(_ id: Int, to title: String) async throws {
        try await userDatabase.userWrite { db in
          try RemindersList.find(id).update { $0.title = title }.execute(db)
        }
      }
    }
  }
#endif
