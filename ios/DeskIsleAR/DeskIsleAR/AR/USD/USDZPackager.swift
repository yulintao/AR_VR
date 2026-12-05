import Foundation

/// 自己封 USDZ：USDZ 就是"不压缩、且每个文件数据起点按 64 字节对齐"的 ZIP。
///
/// 不用第三方库的原因很实际——iOS 上没有现成的 ZIP 写入能力，
/// 而 Apple 的 usdzconvert 又不在设备上。规则本身很短，自己写反而更可控：
///
/// - 所有 entry 用 stored（method 0），不允许 deflate
/// - 文件数据起始偏移必须是 64 的倍数，靠 extra field 补白
/// - usda 根层放在第一个 entry，读取器按顺序找根层
enum USDZPackager {

    struct Entry {
        let name: String
        let data: Data
    }

    enum PackError: Error {
        case tooLarge
    }

    static func package(rootLayerName: String, entries: [Entry]) throws -> Data {
        var output = Data()
        var central = Data()

        let ordered = entries

        for entry in ordered {
            let nameBytes = Array(entry.name.utf8)
            let crc = crc32(entry.data)
            let size = UInt32(entry.data.count)

            // 先算文件名与 extra field：extra 长度要满足
            // (dataOffset + nameLen + extraLen) % 64 == 0，且 extraLen 至少 4
            let headerSize = 30
            let offsetSoFar = output.count
            let base = offsetSoFar + headerSize + nameBytes.count + 4
            let pad = (64 - (base % 64)) % 64
            let extraLen = 4 + pad

            // ---- local file header
            output.append(uint32: 0x0403_4b50)
            output.append(uint16: 20)          // version needed
            output.append(uint16: 0)           // flags
            output.append(uint16: 0)           // method: stored
            output.append(uint16: 0)           // mod time
            output.append(uint16: 0x21)        // mod date (1980-01-01)
            output.append(uint32: crc)
            output.append(uint32: size)
            output.append(uint32: size)
            output.append(uint16: UInt16(nameBytes.count))
            output.append(uint16: UInt16(extraLen))
            output.append(contentsOf: nameBytes)
            // extra field：头部 2 字节 ID + 2 字节长度，其余填 0 做对齐
            output.append(uint16: 0x0001)
            output.append(uint16: UInt16(pad))
            output.append(contentsOf: [UInt8](repeating: 0, count: pad))

            let dataOffset = output.count
            assert(dataOffset % 64 == 0, "美元包要求 64 字节对齐，这里是 \(dataOffset)")
            output.append(entry.data)

            // ---- central directory entry
            central.append(uint32: 0x0201_4b50)
            central.append(uint16: 20)         // version made by
            central.append(uint16: 20)         // version needed
            central.append(uint16: 0)
            central.append(uint16: 0)
            central.append(uint16: 0)
            central.append(uint16: 0x21)
            central.append(uint32: crc)
            central.append(uint32: size)
            central.append(uint32: size)
            central.append(uint16: UInt16(nameBytes.count))
            central.append(uint16: UInt16(extraLen))
            central.append(uint16: 0)          // comment length
            central.append(uint16: 0)          // disk number
            central.append(uint16: 0)          // internal attrs
            central.append(uint32: 0)          // external attrs
            central.append(uint32: UInt32(dataOffset))
            central.append(contentsOf: nameBytes)
            central.append(uint16: 0x0001)
            central.append(uint16: UInt16(pad))
            central.append(contentsOf: [UInt8](repeating: 0, count: pad))
        }

        let centralOffset = output.count
        output.append(central)
        let centralSize = central.count

        // ---- end of central directory
        output.append(uint32: 0x0605_4b50)
        output.append(uint16: 0)
        output.append(uint16: 0)
        output.append(uint16: UInt16(ordered.count))
        output.append(uint16: UInt16(ordered.count))
        output.append(uint32: UInt32(centralSize))
        output.append(uint32: UInt32(centralOffset))
        output.append(uint16: 0)

        if output.count > 3_500_000_000 { throw PackError.tooLarge }
        return output
    }

    // MARK: - CRC32

    private static let crcTable: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    static func crc32(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        data.withUnsafeBytes { raw in
            for byte in raw.bindMemory(to: UInt8.self) {
                c = crcTable[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8)
            }
        }
        return c ^ 0xFFFF_FFFF
    }
}

// MARK: - 小端写入

private extension Data {
    mutating func append(uint16 value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
    }

    mutating func append(uint32 value: UInt32) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 24) & 0xFF))
    }
}