import Foundation

/// Gemini 单图问答客户端（用于 take_photo 工具调用）
public enum GeminiVisionClient {
    public static let prompt = "This photo was just taken by the camera on the user's smart glasses, from their point of view. Answer the question from the photo, briefly and factually in the user's language. If the photo does not show the answer, say what it does show."

    internal static func buildRequestBody(jpeg: Data, question: String, googleSearch: Bool = true) -> [String: Any] {
        var body: [String: Any] = [
            "contents": [
                [
                    "parts": [
                        ["inlineData": ["mimeType": "image/jpeg", "data": jpeg.base64EncodedString()]],
                        ["text": "\(prompt)\nQuestion: \(question)"],
                    ],
                ],
            ],
        ]
        if googleSearch {
            body["tools"] = [["googleSearch": [String: Any]()]]
        }
        return body
    }

    public static func ask(apiKey: String, model: String, jpeg: Data, question: String, googleSearch: Bool = true) async throws -> String {
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent") else {
            throw NSError(domain: "GeminiVision", code: -1, userInfo: [NSLocalizedDescriptionKey: L("无效的模型名称", "Invalid model name")])
        }
        let body = buildRequestBody(jpeg: jpeg, question: question, googleSearch: googleSearch)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(code) else {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw NSError(domain: "GeminiVision", code: code, userInfo: [NSLocalizedDescriptionKey: "HTTP \(code): \(text.prefix(200))"])
        }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = root["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            return ""
        }
        return parts.compactMap { $0["text"] as? String }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
