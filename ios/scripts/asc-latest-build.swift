// App Store Connect에 올라간 빌드 중 가장 큰 빌드 번호(CFBundleVersion)를 출력한다.
// testflight.sh가 다음 빌드 번호를 정할 때 쓴다. 외부 의존성 없이 CryptoKit으로 JWT(ES256)를 만든다.
//
//   xcrun swift asc-latest-build.swift <번들 ID> <키 ID> <Issuer ID> <.p8 경로>
//
// 출력: 정수 하나 (빌드가 없으면 0). 실패하면 stderr에 이유를 쓰고 종료 코드 1.
import CryptoKit
import Foundation

let args = CommandLine.arguments
guard args.count == 5 else {
    FileHandle.standardError.write("사용법: asc-latest-build.swift <번들 ID> <키 ID> <Issuer ID> <.p8 경로>\n".data(using: .utf8)!)
    exit(2)
}
let (bundleID, keyID, issuerID, keyPath) = (args[1], args[2], args[3], args[4])

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(1)
}

func base64URL(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

// App Store Connect API 토큰: ES256, 유효기간 최대 20분
func makeToken() -> String {
    guard let pem = try? String(contentsOfFile: keyPath, encoding: .utf8) else { fail("키 파일을 읽을 수 없음: \(keyPath)") }
    guard let key = try? P256.Signing.PrivateKey(pemRepresentation: pem) else { fail("키 파일이 P-256 PEM이 아님: \(keyPath)") }
    let now = Int(Date().timeIntervalSince1970)
    let header = #"{"alg":"ES256","kid":"\#(keyID)","typ":"JWT"}"#
    let payload = #"{"iss":"\#(issuerID)","iat":\#(now),"exp":\#(now + 600),"aud":"appstoreconnect-v1"}"#
    let signingInput = base64URL(Data(header.utf8)) + "." + base64URL(Data(payload.utf8))
    guard let signature = try? key.signature(for: Data(signingInput.utf8)) else { fail("JWT 서명 실패") }
    return signingInput + "." + base64URL(signature.rawRepresentation)
}

let token = makeToken()

func get(_ path: String, _ query: [String: String]) async -> [String: Any] {
    var components = URLComponents(string: "https://api.appstoreconnect.apple.com" + path)!
    components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
    var request = URLRequest(url: components.url!)
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.timeoutInterval = 30
    do {
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let body = String(data: data, encoding: .utf8) ?? ""
            fail("App Store Connect API \(path) 응답 \(status): \(body.prefix(300))")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { fail("JSON 아님: \(path)") }
        return json
    } catch {
        fail("App Store Connect API 요청 실패: \(error.localizedDescription)")
    }
}

let apps = await get("/v1/apps", ["filter[bundleId]": bundleID, "fields[apps]": "bundleId"])
guard let appList = apps["data"] as? [[String: Any]],
      let app = appList.first(where: { ($0["attributes"] as? [String: Any])?["bundleId"] as? String == bundleID }),
      let appID = app["id"] as? String
else { fail("App Store Connect에 \(bundleID) 앱이 없음 (앱을 먼저 등록해야 한다)") }

// 최근 빌드 200개에서 숫자로 가장 큰 빌드 번호. 처리 중(PROCESSING)인 빌드도 포함된다.
let builds = await get("/v1/builds", [
    "filter[app]": appID,
    "sort": "-uploadedDate",
    "limit": "200",
    "fields[builds]": "version",
])
let versions = (builds["data"] as? [[String: Any]] ?? []).compactMap {
    (($0["attributes"] as? [String: Any])?["version"] as? String).flatMap { Int($0) }
}
print(versions.max() ?? 0)
