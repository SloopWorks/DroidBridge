import Foundation
import MachO
import XCTest
@testable import DroidAllyCore

final class ADBPortableLoadClosureTests: XCTestCase {
    private let bundled = "adb-libfixture.dylib"
    private let known = "/usr/lib/libSystem.B.dylib"

    func testValidThinAndUniversalArm64Images() throws {
        let native = image([dependency(known), dependency("@loader_path/" + bundled)])
        let intel = image([dependency("/opt/homebrew/lib/unrelated.dylib")], cpu: UInt32(CPU_TYPE_X86_64))
        try validate(native)
        try validate(universal([(UInt32(CPU_TYPE_X86_64), intel), (UInt32(CPU_TYPE_ARM64), native)]))
        XCTAssertThrowsError(try validate(intel))
        XCTAssertThrowsError(try validate(universal([(UInt32(CPU_TYPE_ARM64), intel)])))
    }

    func testAlternateLoadCommandsUseTheSamePathPolicy() throws {
        for command in [UInt32(LC_LOAD_DYLIB), UInt32(LC_LOAD_WEAK_DYLIB), UInt32(LC_REEXPORT_DYLIB),
                        UInt32(LC_LAZY_LOAD_DYLIB), UInt32(LC_LOAD_UPWARD_DYLIB)] {
            try validate(image([dependency(known, command: command)]))
            XCTAssertThrowsError(try validate(image([dependency("@rpath/" + bundled, command: command)])))
        }
    }

    func testDependenciesMustBeSystemPathsOrKnownSiblingLibraries() throws {
        for path in ["/opt/homebrew/lib/" + bundled, "/usr/lib/../" + bundled, "/System/Library/./" + bundled,
                     "@loader_path/../" + bundled, "@loader_path/adb", "@loader_path/adb-libunknown.dylib", bundled] {
            XCTAssertThrowsError(try validate(image([dependency(path)])), path)
        }
        try validate(image([dependency("/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation")]))
    }

    func testLibraryRoleAndInstallNameAreRequired() throws {
        let id = dependency("@loader_path/" + bundled, command: UInt32(LC_ID_DYLIB))
        let libraryType = UInt32(MH_DYLIB)
        let library = image([id, dependency(known)], type: libraryType)
        try validate(library, name: bundled)
        XCTAssertThrowsError(try validate(library))
        XCTAssertThrowsError(try validate(image([id]), name: bundled))
        XCTAssertThrowsError(try validate(image([dependency(known)], type: libraryType), name: bundled))
        XCTAssertThrowsError(try validate(image([id, id], type: libraryType), name: bundled))
        let otherID = dependency("@loader_path/adb-libother.dylib", command: UInt32(LC_ID_DYLIB))
        XCTAssertThrowsError(try validate(image([otherID], type: libraryType), name: bundled))
    }

    func testMalformedOrTruncatedCommandsFailClosed() throws {
        let valid = image([dependency(known)])
        for length in [0, 4, 28, 31, 39, valid.count - 1] {
            XCTAssertThrowsError(try validate(valid.prefix(length)), "truncation at \(length)")
        }
        let mutations: [(Int, UInt32)] = [(16, 65_537), (20, UInt32.max), (36, 0), (36, 28), (40, 4), (40, UInt32.max)]
        for (offset, invalidValue) in mutations {
            var malformed = valid
            malformed.replaceSubrange(offset..<(offset + 4), with: words([invalidValue]))
            XCTAssertThrowsError(try validate(malformed), "command/header field at \(offset)")
        }
        var missingTerminator = valid
        missingTerminator.replaceSubrange(56..<valid.count, with: repeatElement(UInt8(65), count: valid.count - 56))
        XCTAssertThrowsError(try validate(missingTerminator))
        var invalidUTF8 = valid
        invalidUTF8[56] = 0xFF
        XCTAssertThrowsError(try validate(invalidUTF8))
        XCTAssertThrowsError(try validate(image(Array(repeating: dependency(known), count: 65))))
    }

    func testWrapperPersonalizationPreservesDataSliceSemantics() throws {
        let uuid = words([UInt32(LC_UUID), 24]) + Data(repeating: 1, count: 16)
        let input = image([uuid])
        let slice = (Data([0xff]) + input).dropFirst()
        XCTAssertEqual(slice.startIndex, 1)
        let expected = try AppBinaryIdentity.personalized(input, identifier: "fixture.wrapper")
        let actual = try AppBinaryIdentity.personalized(slice, identifier: "fixture.wrapper")
        XCTAssertEqual(Data(actual), expected)
    }

    private func validate(_ data: Data, name: String = "adb") throws {
        try ADBPortableRuntime.validateLoadCommands(data, named: name, libraries: [bundled])
    }

    private func image(_ commands: [Data], cpu: UInt32 = UInt32(CPU_TYPE_ARM64), type: UInt32 = UInt32(MH_EXECUTE)) -> Data {
        let contents = commands.reduce(into: Data()) { $0.append($1) }
        let header = words([MH_MAGIC_64, cpu, 0, type, UInt32(commands.count), UInt32(contents.count), 0, 0])
        return header + contents
    }

    private func dependency(_ path: String, command: UInt32 = UInt32(LC_LOAD_DYLIB)) -> Data {
        let size = (24 + path.utf8.count + 1 + 7) / 8 * 8
        return words([command, UInt32(size), 24, 0, 0, 0]) + Data(path.utf8) + Data(repeating: 0, count: size - 24 - path.utf8.count)
    }

    private func universal(_ images: [(UInt32, Data)]) -> Data {
        var table = words([FAT_MAGIC, UInt32(images.count)], littleEndian: false)
        var payload = Data()
        let tableSize = 8 + images.count * 20
        for (cpu, image) in images {
            table += words([cpu, 0, UInt32(tableSize + payload.count), UInt32(image.count), 0], littleEndian: false)
            payload += image
        }
        return table + payload
    }

    private func words(_ values: [UInt32], littleEndian: Bool = true) -> Data {
        values.reduce(into: Data()) { bytes, value in
            var encoded = littleEndian ? value.littleEndian : value.bigEndian
            withUnsafeBytes(of: &encoded) { bytes.append(contentsOf: $0) }
        }
    }
}
