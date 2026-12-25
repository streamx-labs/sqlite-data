#if canImport(CloudKit)
  import CloudKit
  import ConcurrencyExtras
  import DependenciesTestSupport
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
      func aWaitingChangeThatCannotBeReadDoesNotHoldBackTheOthers() async throws {
        try await seed(1)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        try await syncEngine.metadatabase.write {
          try $0.execute(
            sql: """
              INSERT INTO "sqlitedata_icloud_pendingRecordZoneChanges" ("pendingRecordZoneChange")
              VALUES (x'00')
              """
          )
        }

        setQuota(1)
        await withKnownIssue { try await syncEngine.sendChanges() }

        #expect(title(1) == "List 1")
        try #expect(waitingChanges().isEmpty)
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

      /// The other list's save conflicts with the server's copy and is queued again: it was never refused.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(.taskLocal($quota, 1), .taskLocal($syncEngineDelegate, QuotaExceededDelegate()))
      func itEndsWithTheLastRefusedSave() async throws {
        try await seed(1)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        try await seed(2)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        setQuota(2)
        try editOnAnotherDevice(1, title: "Server")
        try await rename(1, to: "Edited")
        try await syncEngine.sendChanges()

        #expect(title(2) == "List 2")
        #expect(syncEngine.pendingPrivateRecordZoneChanges == [.saveRecord(RemindersList.recordID(for: 1))])
        #expect(reported == [.init(quotaExceeded: true, scope: .private), .init(quotaExceeded: false, scope: .private)])
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
      }

      /// Its retry meets the other device's newer edit first: that one stays, on both.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(.taskLocal($quota, 1), .taskLocal($syncEngineDelegate, QuotaExceededDelegate()))
      func aRefusedEditDoesNotReplaceANewerOne() async throws {
        try await seed(1)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        setQuota(0)
        try await withDependencies {
          $0.currentTime.now += 30
        } operation: {
          try await rename(1, to: "Refused")
        }
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        try #expect(waitingChanges() == [.saveRecord(RemindersList.recordID(for: 1))])

        setQuota(1)
        try withDependencies {
          $0.currentTime.now += 60
        } operation: {
          try editOnAnotherDevice(1, title: "Newer")
        }
        try await syncEngine.sendChanges()
        #expect(reported == [.init(quotaExceeded: true, scope: .private)])
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        #expect(title(1) == "Newer")
        try #expect(localTitle(1) == "Newer")
        #expect(reported == [.init(quotaExceeded: true, scope: .private), .init(quotaExceeded: false, scope: .private)])
      }

      /// `CKSyncEngine` sends many saves in batches, each with its own answer.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(.taskLocal($quota, 0), .taskLocal($syncEngineDelegate, QuotaExceededDelegate()))
      func aRetryAnsweredInBatchesEndsWithTheLastOne() async throws {
        try await seed(1, 2, 3)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        // Held, the retries are queued but not sent.
        syncEngine.setZoneGuard(ZoneGuard(isHeld: { _ in true }, zoneDeleted: { _, _, _ in .keepLocal }))
        try await syncEngine.sendChanges()
        #expect(syncEngine.pendingPrivateRecordZoneChanges.count == 3)

        await answer(saved: [1], failed: [2])
        try #expect(waitingChanges() == [.saveRecord(RemindersList.recordID(for: 2))])
        #expect(syncEngine.pendingPrivateRecordZoneChanges == [.saveRecord(RemindersList.recordID(for: 3))])

        await answer(saved: [3])
        try #expect(waitingChanges().isEmpty)
        #expect(syncEngine.pendingPrivateRecordZoneChanges == [.saveRecord(RemindersList.recordID(for: 2))])
        #expect(reported == [.init(quotaExceeded: true, scope: .private)])

        await answer(saved: [2])
        #expect(reported == [.init(quotaExceeded: true, scope: .private), .init(quotaExceeded: false, scope: .private)])
      }

      /// `CKSyncEngine` tries one again that met a network error, and drops one whose row is gone.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(.taskLocal($quota, 0), .taskLocal($syncEngineDelegate, QuotaExceededDelegate()))
      func aRetryCountsUntilItsLastAnswer() async throws {
        try await seed(1, 2, 3)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        syncEngine.setZoneGuard(ZoneGuard(isHeld: { _ in true }, zoneDeleted: { _, _, _ in .keepLocal }))
        try await syncEngine.sendChanges()

        syncEngine.private.state.remove(
          pendingRecordZoneChanges: [.saveRecord(RemindersList.recordID(for: 3))]
        )
        await answer(saved: [1], failed: [2], with: .networkFailure)
        #expect(reported == [.init(quotaExceeded: true, scope: .private)])

        await answer(saved: [2])
        #expect(reported == [.init(quotaExceeded: true, scope: .private), .init(quotaExceeded: false, scope: .private)])
      }

      /// As a save whose row is gone when `CKSyncEngine` asks for it: nothing is sent, so nothing answers.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(.taskLocal($quota, 0), .taskLocal($syncEngineDelegate, QuotaExceededDelegate()))
      func aRetryThatIsNeverAnsweredEndsWithTheSend() async throws {
        try await seed(1)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        syncEngine.setZoneGuard(ZoneGuard(isHeld: { _ in true }, zoneDeleted: { _, _, _ in .keepLocal }))
        try await syncEngine.sendChanges()
        #expect(reported == [.init(quotaExceeded: true, scope: .private)])

        syncEngine.private.state.remove(
          pendingRecordZoneChanges: [.saveRecord(RemindersList.recordID(for: 1))]
        )
        try await syncEngine.sendChanges()

        #expect(reported == [.init(quotaExceeded: true, scope: .private), .init(quotaExceeded: false, scope: .private)])
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(.taskLocal($quota, 0), .taskLocal($syncEngineDelegate, QuotaExceededDelegate()))
      func whatWentThroughNoLongerWaits() async throws {
        try await seed(1, 2, 3)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        await answer(saved: [1], failed: [2])

        try #expect(
          Set(waitingChanges()) == [
            .saveRecord(RemindersList.recordID(for: 2)), .saveRecord(RemindersList.recordID(for: 3)),
          ]
        )
        #expect(syncEngine.pendingPrivateRecordZoneChanges.isEmpty)
        #expect(reported == [.init(quotaExceeded: true, scope: .private)])

        setQuota(3)
        try await syncEngine.sendChanges()
        #expect(title(1) == nil)
        #expect(title(3) == "List 3")
        #expect(reported == [.init(quotaExceeded: true, scope: .private), .init(quotaExceeded: false, scope: .private)])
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

      /// `CKSyncEngine` sends the deletion by itself: nobody has to call `sendChanges`.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(.taskLocal($quota, 0), .taskLocal($syncEngineDelegate, QuotaExceededDelegate()))
      func aDeletionGoingThroughEndsItToo() async throws {
        try await seed(1)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        try await userDatabase.userWrite { db in
          try RemindersList.find(1).delete().execute(db)
        }
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        try #expect(waitingChanges().isEmpty)
        #expect(reported == [.init(quotaExceeded: true, scope: .private), .init(quotaExceeded: false, scope: .private)])
      }

      /// The refused edit has no row left to send, so its retry is never answered.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(.taskLocal($quota, 1), .taskLocal($syncEngineDelegate, QuotaExceededDelegate()))
      func aRowDeletedOnAnotherDeviceEndsIt() async throws {
        try await seed(1)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        setQuota(0)
        try await rename(1, to: "Refused")
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        try await syncEngine.modifyRecords(
          scope: .private, deleting: [RemindersList.recordID(for: 1)]
        ).notify()
        try #expect(localTitle(1) == nil)
        #expect(reported == [.init(quotaExceeded: true, scope: .private)])
        try await syncEngine.sendChanges()

        #expect(reported == [.init(quotaExceeded: true, scope: .private), .init(quotaExceeded: false, scope: .private)])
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
        await answer(failed: [1], from: stopped)
        try #expect(waitingChanges() == [.saveRecord(RemindersList.recordID(for: 1))])

        try await syncEngine.start()
        try await syncEngine.processPendingDatabaseChanges(scope: .private)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        #expect(title(1) == "List 1")
        #expect(reported.isEmpty)
      }

      /// Or after the next start, which then has nothing to send.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(.taskLocal($quota, 0), .taskLocal($syncEngineDelegate, QuotaExceededDelegate()))
      func whatAStoppedEngineWasRefusedAfterTheNextStartIsSentToo() async throws {
        try await seed(1)
        let stopped = syncEngine.private
        stopped.state.removePendingChanges()
        syncEngine.stop()
        try await syncEngine.start()
        try await syncEngine.processPendingDatabaseChanges(scope: .private)
        await answer(failed: [1], from: stopped)
        #expect(reported.isEmpty)

        setQuota(1)
        try await syncEngine.sendChanges()
        #expect(title(1) == "List 1")
        #expect(reported.isEmpty)
      }

      /// What the app hears last is how it is, also when it stops the engine right away.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(.taskLocal($quota, 0), .taskLocal($syncEngineDelegate, QuotaExceededDelegate(stopsWhenFull: true)))
      func aStopDuringTheReportIsReportedAfterIt() async throws {
        try await seed(1)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        #expect(!syncEngine.isRunning)
        #expect(reported == [.init(quotaExceeded: true, scope: .private), .init(quotaExceeded: false, scope: .private)])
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

      /// As one batch's answer, its saves out of the queue.
      private func answer(
        saved: [Int] = [],
        failed: [Int] = [],
        with error: CKError.Code = .quotaExceeded,
        from engine: MockSyncEngine? = nil
      ) async {
        let engine = engine ?? syncEngine.private
        func record(_ id: Int) -> CKRecord {
          CKRecord(recordType: RemindersList.tableName, recordID: RemindersList.recordID(for: id))
        }
        engine.state.remove(
          pendingRecordZoneChanges: (saved + failed).map { .saveRecord(RemindersList.recordID(for: $0)) }
        )
        await syncEngine.handleEvent(
          .sentRecordZoneChanges(
            savedRecords: saved.map(record),
            failedRecordSaves: failed.map { (record: record($0), error: CKError(error)) },
            deletedRecordIDs: [],
            failedRecordDeletes: [:]
          ),
          syncEngine: engine
        )
      }

      private func editOnAnotherDevice(_ id: Int, title: String) throws {
        let record = try container.privateCloudDatabase.record(for: RemindersList.recordID(for: id))
        record.setValue(title, forKey: "title", at: now)
        _ = try syncEngine.modifyRecords(scope: .private, saving: [record])
      }

      private func localTitle(_ id: Int) throws -> String? {
        try userDatabase.database.read { db in
          try RemindersList.find(id).select(\.title).fetchOne(db)
        }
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
