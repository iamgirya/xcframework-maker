import Foundation
public struct ModifyMinVersionInfoIfNeeded {
  var run: (Path, Path, Log?) throws -> Void

  public func callAsFunction(
    device: Path,
    simulator: Path,
    _ log: Log? = nil
  ) throws {
    try run(device, simulator, log)
  }
}
public extension ModifyMinVersionInfoIfNeeded {

  // Global version constants used for both vtool and manual Mach-O patching.
  // minOS is passed to vtool as the minimum deployment target,
  // sdk is used as the SDK version and for encoding LC_VERSION_MIN_IPHONEOS.
  private static let minOS: (major: UInt32, minor: UInt32, patch: UInt32) = (15, 5, 0)
  private static let sdk:  (major: UInt32, minor: UInt32, patch: UInt32)  = (17, 2, 0)

  static func live(
    runShellCommand: RunShellCommand = .live()
  ) -> Self {
    .init { deviceFramework, simulatorFramework, log in
      log?(.normal, "[ModifyMinVersionInfoIfNeeded]")
      log?(.verbose, "- deviceFramework: \(deviceFramework.string)")
      log?(.verbose, "- simulatorFramework: \(simulatorFramework.string)")

      // DEVICE
      let deviceBinary = deviceFramework.addingComponent(deviceFramework.filenameExcludingExtension)
      if !isBuildVersionExist(shellOut: try runShellCommand("otool -l \(deviceBinary.string)")) {
        do {
          // Fast path: try to use vtool to inject LC_BUILD_VERSION if there is
          // already enough room in the Mach-O load commands region.
          _ = try runShellCommand(
            "vtool -set-build-version 2 \(minOS.major) \(sdk.major).\(sdk.minor) \(deviceBinary.string) -output \(deviceBinary.string)",
            log?.indented()
          )
        } catch {
          let message = String(describing: error)
          if message.contains("not enough space to hold load commands") {
            // Fallback path: when vtool cannot add a new load command because
            // the load commands region is fully packed, we patch the Mach-O
            // in-place. We replace an existing LC_DATA_IN_CODE (16 bytes)
            // with LC_VERSION_MIN_IPHONEOS, reusing its 16-byte slot.
            try patchMinVersionCommandInMachO(
              binaryPath: deviceBinary,
              archName: "arm64",
              log: log?.indented()
            )
          } else {
            throw error
          }
        }
      }

      // SIMULATOR
      let simulatorBinary = simulatorFramework.addingComponent(simulatorFramework.filenameExcludingExtension)
      if !isBuildVersionExist(shellOut: try runShellCommand("otool -l \(simulatorBinary.string)")) {
        do {
          _ = try runShellCommand(
            "vtool -set-build-version 7 \(minOS.major) \(sdk.major).\(sdk.minor) \(simulatorBinary.string) -output \(simulatorBinary.string)",
            log?.indented()
          )
        } catch {
          let message = String(describing: error)
          if message.contains("not enough space to hold load commands") {
            // Use "x86_64" for Intel simulator slices
            try patchMinVersionCommandInMachO(
              binaryPath: simulatorBinary,
              archName: "x86_64",
              log: log?.indented()
            )
          } else {
            throw error
          }
        }
      }
    }
  }

  private static func isBuildVersionExist(shellOut: String) -> Bool {
    shellOut.contains("LC_VERSION_MIN_IPHONEOS")
    || shellOut.contains("LC_BUILD_VERSION")
  }

  /// Manually patches a Mach-O binary (device or simulator slice) to inject
  /// deployment information when vtool cannot be used.
  ///
  /// The function:
  /// - Reads the binary (fat or thin Mach-O).
  /// - Selects the desired architecture slice (arm64 / x86_64).
  /// - Iterates over load commands of that slice.
  /// - Finds LC_DATA_IN_CODE with cmdsize == 16 and replaces it in-place
  ///   with LC_VERSION_MIN_IPHONEOS, encoding minOS and sdk into the
  ///   existing 16-byte slot.
  ///
  /// This keeps ncmds and sizeofcmds unchanged and does not move any segments,
  /// so the file layout remains valid while providing enough platform
  /// information for xcodebuild -create-xcframework.
  private static func patchMinVersionCommandInMachO(
    binaryPath: Path,
    archName: String,
    log: Log?
  ) throws {
    enum PatchError: Error, CustomStringConvertible {
      case unknownArch(String)
      case sliceNotFound(String)
      case unexpectedMagic(UInt32)
      case loadCommandNotFound

      var description: String {
        switch self {
        case .unknownArch(let a):
          return "Unknown arch '\(a)', expected 'arm64' or 'x86_64'"
        case .sliceNotFound(let a):
          return "Mach-O slice with arch=\(a) not found in FAT binary"
        case .unexpectedMagic(let m):
          return String(format: "Unexpected Mach-O magic: 0x%08x", m)
        case .loadCommandNotFound:
          return "LC_DATA_IN_CODE (cmd=0x29, cmdsize=16) not found — nothing to patch"
        }
      }
    }

    func logVerbose(_ message: String) {
      log?(.verbose, message)
    }

    // Mach-O and FAT magic constants.
    let MH_MAGIC_64: UInt32      = 0xfeedfacf

    let FAT_MAGIC: UInt32        = 0xcafebabe
    let FAT_CIGAM: UInt32        = 0xbebafeca

    let CPU_TYPE_ARM64: UInt32   = 0x0100_000c
    let CPU_TYPE_X86_64: UInt32  = 0x0100_0007

    let LC_DATA_IN_CODE: UInt32          = 0x29
    let LC_VERSION_MIN_IPHONEOS: UInt32  = 0x25

    func encodeVersion(_ major: UInt32, _ minor: UInt32, _ patch: UInt32 = 0) -> UInt32 {
      return (major << 16) | (minor << 8) | patch
    }

    // Encode global minOS / sdk tuples into Mach-O version integers.
    let minOSEncoded: UInt32 = encodeVersion(minOS.major, minOS.minor, minOS.patch)
    let sdkEncoded:  UInt32 = encodeVersion(sdk.major, sdk.minor, sdk.patch)

    let desiredCpuType: UInt32
    switch archName {
    case "arm64":
      desiredCpuType = CPU_TYPE_ARM64
    case "x86_64":
      desiredCpuType = CPU_TYPE_X86_64
    default:
      throw PatchError.unknownArch(archName)
    }

    logVerbose("[patchMinVersionCommandInMachO] binary=\(binaryPath.string), arch=\(archName)")

    // Read the entire binary into memory.
    var data = try Data(contentsOf: URL(fileURLWithPath: binaryPath.string))

    // Helpers to load/store 32-bit values from Data.
    func loadBEUInt32(_ offset: Int) -> UInt32 {
      data.withUnsafeBytes { raw -> UInt32 in
        let v = raw.load(fromByteOffset: offset, as: UInt32.self)
        return UInt32(bigEndian: v)
      }
    }

    func loadLEUInt32(_ offset: Int) -> UInt32 {
      data.withUnsafeBytes { raw -> UInt32 in
        let v = raw.load(fromByteOffset: offset, as: UInt32.self)
        return UInt32(littleEndian: v)
      }
    }

    func storeLEUInt32(_ offset: Int, _ value: UInt32) {
      var v = UInt32(littleEndian: value)
      withUnsafeBytes(of: &v) { bytes in
        data.replaceSubrange(offset ..< offset + 4, with: bytes)
      }
    }

    // Detect FAT header (universal binary) or a thin Mach-O.
    let magicBE = loadBEUInt32(0)
    let machoBase: Int

    if magicBE == FAT_MAGIC || magicBE == FAT_CIGAM {
      // FAT header: struct fat_header { uint32_t magic; uint32_t nfat_arch; }
      let nfatArch = loadBEUInt32(4)
      logVerbose("FAT header detected, nfat_arch=\(nfatArch)")

      var foundOffset: UInt32?
      var foundSize: UInt32?

      // struct fat_arch { uint32_t cputype, cpusubtype, offset, size, align; }
      for i in 0..<nfatArch {
        let base = 8 + Int(i) * 20
        let cputype  = loadBEUInt32(base + 0)
        _ = loadBEUInt32(base + 4) // cpusubtype (not needed)
        let offset   = loadBEUInt32(base + 8)
        let size     = loadBEUInt32(base + 12)
        // let align  = loadBEUInt32(base + 16)

        logVerbose("FAT slice \(i): cputype=0x" + String(cputype, radix: 16) + " offset=\(offset) size=\(size)")

        if cputype == desiredCpuType {
          foundOffset = offset
          foundSize = size
          break
        }
      }

      guard let archOffset = foundOffset, let archSize = foundSize else {
        throw PatchError.sliceNotFound(archName)
      }

      logVerbose("Using slice arch=\(archName), offset=\(archOffset), size=\(archSize)")
      machoBase = Int(archOffset)
    } else {
      // Thin Mach-O, no FAT wrapper.
      machoBase = 0
    }

    // Parse mach_header_64 inside the selected slice.
    // struct mach_header_64 {
    //   uint32_t magic;
    //   int32_t  cputype;
    //   int32_t  cpusubtype;
    //   uint32_t filetype;
    //   uint32_t ncmds;
    //   uint32_t sizeofcmds;
    //   uint32_t flags;
    //   uint32_t reserved;
    // };

    let hdrOff = machoBase
    let magicLE = loadLEUInt32(hdrOff + 0)
    if magicLE != MH_MAGIC_64 {
      throw PatchError.unexpectedMagic(magicLE)
    }

    let ncmds = loadLEUInt32(hdrOff + 16)
    let sizeofcmds = loadLEUInt32(hdrOff + 20)

    logVerbose("Mach-O slice header: ncmds=\(ncmds), sizeofcmds=\(sizeofcmds)")

    // Iterate over load commands and patch LC_DATA_IN_CODE in-place.
    var offset = hdrOff + 32 // sizeof(mach_header_64)
    var patched = false

    for i in 0..<ncmds {
      let cmd      = loadLEUInt32(offset + 0)
      let cmdsize  = loadLEUInt32(offset + 4)

      if cmd == LC_DATA_IN_CODE && cmdsize == 16 {
        logVerbose("Found LC_DATA_IN_CODE at load command #\(i), file offset \(offset)")

        // Replace LC_DATA_IN_CODE with LC_VERSION_MIN_IPHONEOS.
        storeLEUInt32(offset + 0, LC_VERSION_MIN_IPHONEOS)
        // cmdsize (offset + 4) remains 16.

        // Write encoded minOS and sdk into the command payload.
        storeLEUInt32(offset + 8, minOSEncoded)
        storeLEUInt32(offset + 12, sdkEncoded)

        patched = true
        logVerbose("Patched to LC_VERSION_MIN_IPHONEOS (minOS \(minOS.major).\(minOS.minor), sdk \(sdk.major).\(sdk.minor))")
        break
      }

      offset += Int(cmdsize)
    }

    if !patched {
      throw PatchError.loadCommandNotFound
    }

    try data.write(to: URL(fileURLWithPath: binaryPath.string), options: .atomic)
    logVerbose("Mach-O patch complete, file rewritten")
  }
}
