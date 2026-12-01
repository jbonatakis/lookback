import Foundation
import SQLite3
import Testing
@testable import Lookback

struct AntigravityReaderTests {
    @Test func testImportAndRefreshLiveTranscript() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let uuid = UUID().uuidString
        let logs = directory.appendingPathComponent("brain/\(uuid)/.system_generated/logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let file = logs.appendingPathComponent("transcript_full.jsonl")
        var db: OpaquePointer?
        #expect(sqlite3_open(directory.appendingPathComponent("conversation_summaries.db").path, &db) == SQLITE_OK)
        defer { if let db { sqlite3_close(db) } }
        #expect(sqlite3_exec(db, """
            PRAGMA journal_mode=WAL;
            CREATE TABLE conversation_summaries(conversation_id, title, workspace_uris, last_modified_time);
            INSERT INTO conversation_summaries VALUES('\(uuid)', 'Test', '["file:///tmp/my%20project"]', '2026-01-01 00:00:00');
            """, nil, nil, nil) == SQLITE_OK)

        let initial = #"""
        {"step_index":0,"type":"USER_INPUT","content":"<USER_REQUEST>\nQuestion\n</USER_REQUEST>\n<ADDITIONAL_METADATA>private</ADDITIONAL_METADATA>"}
        broken line
        {"step_index":1,"type":"PLANNER_RESPONSE","thinking":"private","tool_calls":[{"name":"list_directory"},{"name":"view_file","args":{"AbsolutePath":"/tmp/File.swift","StartLine":4}}]}
        """#
        try initial.write(to: file, atomically: true, encoding: .utf8)
        let reader = AntigravityReader(directory: directory)
        let snapshot = try reader.catalogSnapshot()
        let info = try #require(snapshot.listSessions().first)
        #expect(info.workingDirectory == "/tmp/my project")
        let first = try snapshot.readSession(info.id)
        #expect(first.transcript.map(\.id) == ["step-0", "step-1"])
        #expect(first.transcript[0].blocks == [.text("Question")])
        #expect(first.transcript[1].blocks == [.toolCall(id: "1-0", name: "list_directory", inputJSON: nil),
                                               .toolCall(id: "1-1", name: "view_file", inputJSON: try JSONSerialization.data(withJSONObject: ["AbsolutePath": "/tmp/File.swift", "StartLine": 4], options: .sortedKeys))])

        let reply = #"{"step_index":3,"type":"PLANNER_RESPONSE","content":"Answer","thinking":"private","created_at":"2026-01-01T00:00:04Z"}"#
        try (initial + "\n" + reply + "\n" + reply).write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: info.modifiedAt.addingTimeInterval(2)], ofItemAtPath: file.path)
        // AGY closes the last writer when the turn finishes, removing its WAL sidecars.
        #expect(sqlite3_close(db) == SQLITE_OK)
        db = nil
        let refreshed = try reader.catalogSnapshot()
        let next = try refreshed.readSession(info.id)
        let nextInfo = try #require(next.info)
        #expect(nextInfo.modifiedAt > info.modifiedAt)
        #expect(next.transcript.map(\.id) == ["step-0", "step-1", "step-3"])
        #expect(next.transcript.last?.blocks == [.text("Answer")])
        #expect(next.transcript.last?.parentID == "step-1")
        #expect(next.transcript.last?.recordedIndex == 2)
        #expect(next.transcript.last?.timestamp != nil)

        let checks = #"""
        {"step_index":4,"type":"PLANNER_RESPONSE","tool_calls":[{"name":"run_command"},{"name":"run_command"}]}
        {"step_index":6,"type":"GENERIC","status":"ERROR","content":"Command exited with code 1.\n\nCommand output:\nsecond"}
        {"step_index":5,"type":"GENERIC","status":"DONE","content":"Created At: 2026-01-01\nCompleted At: 2026-01-01\nCommand exited with code 0.\n\nCommand output:\nfirst\nCommand exited with code 3."}
        {"step_index":7,"type":"PLANNER_RESPONSE","tool_calls":[{"name":"run_command"},{"name":"run_command"}]}
        {"step_index":9,"type":"GENERIC","status":"DONE","content":"unpaired"}
        """#
        try (initial + "\n" + reply + "\n" + checks).write(to: file, atomically: true, encoding: .utf8)
        let batch = try reader.readSession(info.id)
        #expect(batch.transcript.map(\.id).suffix(4) == ["step-4", "step-5", "step-6", "step-7"])
        for (index, code, text) in [(5, 0, "first\nCommand exited with code 3."), (6, 1, "second")] {
            let result = try #require(batch.transcript.first { $0.id == "step-\(index)" })
            guard case .toolResult(let id, let json?, let error) = result.blocks.first else {
                Issue.record("Expected a tool result"); return
            }
            let payload = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
            #expect(id == "4-\(index - 5)")
            #expect(error == (code != 0))
            #expect(payload["exit_code"] as? Int == code)
            #expect(payload["output"] as? String == text)
        }

    }
}
