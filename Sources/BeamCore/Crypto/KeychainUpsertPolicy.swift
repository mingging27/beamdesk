/// Result of an atomic update-first Keychain upsert (`SecItemUpdate`, then `SecItemAdd` ONLY on `errSecItemNotFound`).
public enum KeychainUpsertResult: Equatable, Sendable {
    case updated
    case added
    case failed(statusCode: Int32)

    public var errorCode: Int32? {
        if case let .failed(code) = self { return code }
        return nil
    }
}

/// Update-first Keychain persistence helper: avoids deleting existing credentials before saving and reports OSStatus errors without leaking key bytes.
public enum KeychainUpsertPolicy {
    static let successStatus: Int32 = 0           // errSecSuccess
    static let itemNotFoundStatus: Int32 = -25300 // errSecItemNotFound

    public static func upsert(
        update: () -> Int32,
        add: () -> Int32
    ) -> KeychainUpsertResult {
        let updateStatus = update()
        if updateStatus == successStatus {
            return .updated
        }
        if updateStatus == itemNotFoundStatus {
            let addStatus = add()
            return addStatus == successStatus ? .added : .failed(statusCode: addStatus)
        }
        return .failed(statusCode: updateStatus)
    }

    public static func userFacingSaveError(statusCode: Int32) -> String {
        "Keychain에 접속 키를 저장하지 못했습니다 (오류 코드: \(statusCode)). 다음 실행 시 다시 페어링이 필요할 수 있습니다."
    }
}
