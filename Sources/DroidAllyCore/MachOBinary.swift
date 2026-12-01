import Foundation
import MachO

/// Reads bounded thin and universal Mach-O headers without loading the executable.
struct MachOBinary {
    enum ParseError: Error { case invalid }

    struct Slice {
        let range: Range<Int>
        let littleEndian: Bool
        let is64Bit: Bool
        let cpuType: UInt32
        let fileType: UInt32
    }

    struct Command {
        let identifier: UInt32
        let range: Range<Int>
    }

    let bytes: Data

    func slices() throws -> [Slice] {
        let magic = try word(0, littleEndian: false)
        guard [FAT_MAGIC, FAT_CIGAM, FAT_MAGIC_64, FAT_CIGAM_64].contains(UInt32(magic)) else {
            return [try slice(in: 0..<bytes.count)]
        }
        let littleEndian = magic == FAT_CIGAM || magic == FAT_CIGAM_64
        let wide = magic == FAT_MAGIC_64 || magic == FAT_CIGAM_64
        let count = Int(try word(4, littleEndian: littleEndian))
        let entrySize = wide ? 32 : 20
        let tableEnd = 8 + count * entrySize
        guard count > 0, count <= 64, tableEnd <= bytes.count else { throw ParseError.invalid }
        var result: [Slice] = []
        for index in 0..<count {
            let entry = 8 + index * entrySize
            let cpuType = UInt32(try word(entry, littleEndian: littleEndian))
            let start = try word(entry + 8, littleEndian: littleEndian, width: wide ? 8 : 4)
            let length = try word(entry + (wide ? 16 : 12), littleEndian: littleEndian, width: wide ? 8 : 4)
            guard start >= UInt64(tableEnd), start <= UInt64(bytes.count), length <= UInt64(bytes.count) - start else {
                throw ParseError.invalid
            }
            let range = Int(start)..<Int(start + length)
            guard !result.contains(where: { $0.range.overlaps(range) }) else { throw ParseError.invalid }
            let candidate = try slice(in: range)
            guard candidate.cpuType == cpuType else { throw ParseError.invalid }
            result.append(candidate)
        }
        return result
    }

    private func slice(in range: Range<Int>) throws -> Slice {
        let start = range.lowerBound
        guard range.count >= 28 else { throw ParseError.invalid }
        let magic = try word(start, littleEndian: false)
        let littleEndian = magic == MH_CIGAM || magic == MH_CIGAM_64
        guard littleEndian || magic == MH_MAGIC || magic == MH_MAGIC_64 else { throw ParseError.invalid }
        let is64Bit = magic == MH_MAGIC_64 || magic == MH_CIGAM_64
        guard !is64Bit || range.count >= 32 else { throw ParseError.invalid }
        return Slice(range: range, littleEndian: littleEndian, is64Bit: is64Bit,
                     cpuType: UInt32(try word(start + 4, littleEndian: littleEndian)),
                     fileType: UInt32(try word(start + 12, littleEndian: littleEndian)))
    }

    func forEachCommand(in slice: Slice, _ visit: (Command) throws -> Void) throws {
        let start = slice.range.lowerBound
        let headerSize = slice.is64Bit ? 32 : 28
        let count = Int(try word(start + 16, littleEndian: slice.littleEndian))
        let length = Int(try word(start + 20, littleEndian: slice.littleEndian))
        guard count > 0, count <= 65_536, length <= slice.range.count - headerSize else { throw ParseError.invalid }
        var cursor = start + headerSize
        let end = cursor + length
        for _ in 0..<count {
            guard cursor <= end - 8 else { throw ParseError.invalid }
            let identifier = UInt32(try word(cursor, littleEndian: slice.littleEndian))
            let size = Int(try word(cursor + 4, littleEndian: slice.littleEndian))
            guard size >= 8, size.isMultiple(of: 4), size <= end - cursor else { throw ParseError.invalid }
            try visit(Command(identifier: identifier, range: cursor..<(cursor + size)))
            cursor += size
        }
        guard cursor == end else { throw ParseError.invalid }
    }

    /// A dylib command's name is a NUL-terminated lc_str within the command.
    func dylibName(in command: Command, slice: Slice) throws -> String {
        let minimumOffset = MemoryLayout<dylib_command>.size
        guard command.range.count > minimumOffset else { throw ParseError.invalid }
        let offset = Int(try word(command.range.lowerBound + 8, littleEndian: slice.littleEndian))
        guard offset >= minimumOffset, offset < command.range.count else { throw ParseError.invalid }
        let start = bytes.startIndex + command.range.lowerBound + offset
        let limit = min(bytes.startIndex + command.range.upperBound, start + Int(PATH_MAX))
        guard let terminator = bytes[start..<limit].firstIndex(of: 0), terminator > start,
              let name = String(bytes: bytes[start..<terminator], encoding: .utf8) else { throw ParseError.invalid }
        return name
    }

    private func word(_ offset: Int, littleEndian: Bool, width: Int = 4) throws -> UInt64 {
        guard offset >= 0, offset <= bytes.count, width <= bytes.count - offset else { throw ParseError.invalid }
        var result: UInt64 = 0
        for index in 0..<width {
            let shift = (littleEndian ? index : width - index - 1) * 8
            result |= UInt64(bytes[bytes.startIndex + offset + index]) << shift
        }
        return result
    }
}
