#if canImport(CloudKit)
  import CloudKit
  import DependenciesTestSupport
  import Foundation
  import SQLiteData
  import Testing

  extension BaseCloudKitTests {
    /// StreamX fork: a value and the date of its last change are merged together, and an edit nobody
    /// timed stays. `isCompleted` stands for a lock and `dueDate` for the date it was last decided.
    @MainActor
    final class DatedColumnsTests: BaseCloudKitTests, @unchecked Sendable {
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(arguments: [true, false])
      func lockedAgainElsewhereLaterStaysLocked(isFetchedFirst: Bool) async throws {
        try await seedLock()
        try await decideHere(false, at: 10)
        let callback = try decideElsewhere(true, at: 30)
        if isFetchedFirst {
          await callback.notify()
          try #expect(here() == Lock(true, 30))
        }
        try await sendUntilSettled()
        try #expect(here() == Lock(true, 30))
        try #expect(onServer() == Lock(true, 30))
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(arguments: [true, false])
      func lockedAgainHereLaterStaysLocked(isFetchedFirst: Bool) async throws {
        try await seedLock()
        try await decideHere(true, at: 40)
        let callback = try decideElsewhere(false, at: 30)
        if isFetchedFirst {
          await callback.notify()
          try #expect(here() == Lock(true, 40))
        }
        try await sendUntilSettled()
        try #expect(here() == Lock(true, 40))
        try #expect(onServer() == Lock(true, 40))
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test func aLaterValueSetWithoutItsDateWins() async throws {
        try await seedLock()
        try await decideHere(true, at: 10)
        try await decideElsewhere(false, at: 30, isDated: false).notify()
        try await sendUntilSettled()
        try #expect(here() == Lock(false, 10))
        try #expect(onServer() == Lock(false, 10))
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(arguments: [true, false])
      func anotherChangeElsewhereLeavesThePairAlone(isFetchedFirst: Bool) async throws {
        try await seedLock()
        try await decideHere(false, at: 10)
        let record = try serverReminder()
        record.setValue("Elsewhere", forKey: "title", at: 30)
        let callback = try syncEngine.modifyRecords(scope: .private, saving: [record])
        if isFetchedFirst { await callback.notify() }
        try await sendUntilSettled()
        try #expect(here() == Lock(false, 10))
        try #expect(onServer() == Lock(false, 10))
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test func anEditMadeWithoutAnEngineStays() async throws {
        try await seedLock()
        let time = try await syncEngine.metadatabase.read {
          try SyncMetadata.find(Reminder.recordID(for: 1)).fetchOne($0)?.userModificationTime
        }
        try await decideHere(false, at: 40)
        // No engine, no triggers: the row's time stays, and nothing is queued.
        try await syncEngine.metadatabase.write {
          try SyncMetadata.find(Reminder.recordID(for: 1))
            .update { $0.userModificationTime = #bind(time ?? 0) }
            .execute($0)
        }
        syncEngine.private.state.remove(
          pendingRecordZoneChanges: [.saveRecord(Reminder.recordID(for: 1))]
        )
        try await decideElsewhere(true, at: 30).notify()
        try #expect(here() == Lock(false, 40))
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test func aWaitingEditStaysOlderAfterAMerge() async throws {
        try await seedLock()
        try await withDependencies { $0.currentTime.now = 10 } operation: {
          try await userDatabase.userWrite {
            try Reminder.find(1).update { $0.title = "Here" }.execute($0)
          }
        }
        for (time, key) in [(Int64(20), "priority"), (30, "title")] {
          let record = try serverReminder()
          if key == "title" {
            record.setValue("Elsewhere", forKey: key, at: time)
          } else {
            record.setValue(3, forKey: key, at: time)
          }
          try await syncEngine.modifyRecords(scope: .private, saving: [record]).notify()
        }
        try await sendUntilSettled()
        let title = try await userDatabase.read { try Reminder.find(1).fetchOne($0)?.title }
        #expect(title == "Elsewhere")
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(arguments: [true, false], [nil, 5.0])
      func aFileSentAgainElsewhereDoesNotReplaceANewerOne(
        isFetchedFirst: Bool, dateWrittenLate: Double?
      ) async throws {
        syncEngine.setDatedColumns(["remindersListAssets": ["coverImage": "coverImageChangedAt"]])
        try await userDatabase.userWrite { db in
          try db.seed {
            RemindersList(id: 1, title: "")
            RemindersListAsset(
              remindersListID: 1, coverImage: Data("old".utf8), coverImageChangedAt: nil
            )
          }
        }
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        try await withDependencies { $0.currentTime.now = 10 } operation: {
          try await userDatabase.userWrite {
            try RemindersListAsset.find(1)
              .update {
                $0.coverImage = #bind(Data("new".utf8))
                $0.coverImageChangedAt = #bind(Date(timeIntervalSince1970: 10))
              }
              .execute($0)
          }
        }
        let recordID = RemindersListAsset.recordID(for: 1)
        let record = try syncEngine.private.database.record(for: recordID)
        record.setBytes([UInt8](Data("old".utf8)), forKey: "coverImage", at: 30)
        if let dateWrittenLate {
          let date = Date(timeIntervalSince1970: dateWrittenLate)
          record.setValue(date, forKey: "coverImageChangedAt", at: 30)
        }
        let callback = try syncEngine.modifyRecords(scope: .private, saving: [record])
        if isFetchedFirst { await callback.notify() }
        try await sendUntilSettled()

        let row = try await userDatabase.read { try RemindersListAsset.find(1).fetchOne($0) }
        #expect(row?.coverImage == Data("new".utf8))
        #expect(row?.coverImageChangedAt == Date(timeIntervalSince1970: 10))
        let sent = try syncEngine.private.database.record(for: recordID)
        let url = try #require((sent["coverImage"] as? CKAsset)?.fileURL)
        @Dependency(\.dataManager) var dataManager
        try #expect(dataManager.load(url) == Data("new".utf8))
        #expect(sent.encryptedValues["coverImageChangedAt"] == Date(timeIntervalSince1970: 10))
      }

      private struct Lock: Equatable {
        var isLocked: Bool
        var decidedAt: Double?
        init(_ isLocked: Bool, _ decidedAt: Double?) {
          self.isLocked = isLocked
          self.decidedAt = decidedAt
        }
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      private func seedLock() async throws {
        syncEngine.setDatedColumns(["reminders": ["isCompleted": "dueDate"]])
        try await userDatabase.userWrite { db in
          try db.seed {
            RemindersList(id: 1, title: "")
            Reminder(
              id: 1, dueDate: Date(timeIntervalSince1970: 0), isCompleted: true, title: "",
              remindersListID: 1
            )
          }
        }
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      private func decideHere(_ isLocked: Bool, at time: Int64) async throws {
        try await withDependencies { $0.currentTime.now = time } operation: {
          try await userDatabase.userWrite {
            try Reminder.find(1)
              .update {
                $0.isCompleted = isLocked
                $0.dueDate = #bind(Date(timeIntervalSince1970: Double(time)))
              }
              .execute($0)
          }
        }
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      private func decideElsewhere(
        _ isLocked: Bool, at time: Int64, isDated: Bool = true
      ) throws -> SyncEngine.ModifyRecordsCallback {
        let record = try serverReminder()
        record.setValue(isLocked, forKey: "isCompleted", at: time)
        if isDated {
          record.setValue(Date(timeIntervalSince1970: Double(time)), forKey: "dueDate", at: time)
        }
        return try syncEngine.modifyRecords(scope: .private, saving: [record])
      }

      /// A conflict is answered by a merge, and the merged row goes with the next send.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      private func sendUntilSettled() async throws {
        while !syncEngine.private.state.pendingRecordZoneChanges.isEmpty {
          try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        }
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      private func serverReminder() throws -> CKRecord {
        try syncEngine.private.database.record(for: Reminder.recordID(for: 1))
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      private func here() throws -> Lock? {
        try userDatabase.database.read { try Reminder.find(1).fetchOne($0) }
          .map { Lock($0.isCompleted, $0.dueDate?.timeIntervalSince1970) }
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      private func onServer() throws -> Lock {
        let values = try serverReminder().encryptedValues
        return Lock(
          values["isCompleted"] as? Int64 == 1, (values["dueDate"] as? Date)?.timeIntervalSince1970
        )
      }
    }
  }
#endif
