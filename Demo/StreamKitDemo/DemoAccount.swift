import Foundation
import Security

/// Only this demo needs this file. It signs in with a Stream Kit account and opens a room in one of its projects.
/// In your own app, your server asks Stream Kit for a token and sends its `url` and `token` to the app:
/// https://streamkit.pubfuse.com/docs#auth
struct DemoAccount {
    struct Room {
        let name: String
        let projectId: String
        let host: RoomLink
    }
    enum Problem: LocalizedError {
        case noProject, signedOut, message(String)
        var errorDescription: String? {
            switch self {
            case .noProject: return "You need a project to go live."
            case .signedOut: return "Please sign in again."
            case .message(let text): return text
            }
        }
    }

    static let server = "https://streamkit.pubfuse.com"
    /// Stream Kit accounts belong to this Pubfuse app. It is a public id, not a secret.
    private static let pubfuseApp = "28a7285b-dae4-4c02-9ef4-b0e313a0f04d"

    private struct Failure: Decodable { let error: String? }

    var signedIn: Bool { Login.token != nil }
    func signOut() { Login.token = nil }

    func signIn(email: String, password: String) async throws {
        struct Answer: Decodable { let token: String }
        let answer: Answer = try await call("POST", "/api/users/login", ["email": email.trimmingCharacters(in: .whitespaces), "password": password])
        Login.token = answer.token
    }

    /// Opens a room and returns the host's way in.
    func startRoom() async throws -> Room {
        struct Project: Decodable { let id: String; let status: String?; let role: String?; let isInternal: Bool? }
        struct List: Decodable { let projects: [Project]? }
        struct Link: Decodable { let link: String }
        struct Bundle: Decodable { let room: String; let host: Link }
        let list: List = try await call("GET", "/api/sk/console/projects")
        guard let project = list.projects?.first(where: { $0.status == "active" && $0.role != "viewer" && $0.isInternal != true }) else { throw Problem.noProject }
        let bundle: Bundle = try await call("POST", "/api/sk/console/projects/\(project.id)/live-room", [:])
        guard let host = RoomLink(bundle.host.link) else { throw Problem.message("Stream Kit sent a link this app can't read.") }
        return Room(name: bundle.room, projectId: project.id, host: host)
    }

    func createProject() async throws {
        struct Answer: Decodable {}
        let _: Answer = try await call("POST", "/api/sk/console/projects", ["name": "My live app"])
    }

    /// One link is for one person, so ask for a new one each time.
    func watchLink(for room: Room) async throws -> URL {
        struct Answer: Decodable { let link: URL }
        let name = room.name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? room.name
        let answer: Answer = try await call("POST", "/api/sk/console/projects/\(room.projectId)/live/\(name)/links", ["role": "viewer"])
        return answer.link
    }

    /// Everyone in a room should know when it is recorded.
    func isRecorded(token: String) async throws -> Bool {
        struct Answer: Decodable { let recording: Bool? }
        let answer: Answer = try await call("POST", "/api/sk/public/join/status", ["token": token])
        return answer.recording ?? false
    }

    private func call<T: Decodable>(_ method: String, _ path: String, _ body: [String: String]? = nil) async throws -> T {
        var request = URLRequest(url: URL(string: Self.server + path)!, timeoutInterval: 15)
        request.httpMethod = method
        request.setValue(Self.pubfuseApp, forHTTPHeaderField: "X-App-Id")
        if let token = Login.token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401, signedIn { signOut(); throw Problem.signedOut }
        guard (200..<300).contains(code) else {
            let reason = try? JSONDecoder().decode(Failure.self, from: data).error
            throw Problem.message(reason ?? "Stream Kit answered with error \(code).")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}

/// The sign-in, kept in the Keychain.
private enum Login {
    private static let item: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "com.pubfuse.streamkit.demo", kSecAttrAccount: "login"]

    static var token: String? {
        get {
            var found: CFTypeRef?
            let query = item.merging([kSecReturnData: true]) { $1 }
            guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return nil }
            return String(data: data, encoding: .utf8)
        }
        set {
            SecItemDelete(item as CFDictionary)
            guard let newValue else { return }
            let new = item.merging([kSecValueData: Data(newValue.utf8), kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { $1 }
            SecItemAdd(new as CFDictionary, nil)
        }
    }
}
