# Build Scripts

This directory contains command-line scripts for archiving and exporting KMReader.

## Usage

### Using Makefile (Recommended)

Run from the project root directory:

```bash
# View all available commands
make help

# Archive commands (custom location)
make archive-ios      # iOS platform
make archive-macos    # macOS platform
make archive-tvos     # tvOS platform

# Archive commands (appears in Xcode Organizer)
make archive-ios-organizer      # iOS platform, appears in Organizer
make archive-macos-organizer   # macOS platform, appears in Organizer
make archive-tvos-organizer    # tvOS platform, appears in Organizer

# Export command
make export ARCHIVE=archives/KMReader-iOS_20240101_120000.xcarchive

# Build all platforms (archive + export)
make release           # Archive and export all platforms (iOS, macOS, tvOS)
make release-organizer # Archive and export all platforms (appears in Organizer)

# Clean commands
make clean-archives   # Remove all archives
make clean-exports    # Remove all exports
make clean            # Remove archives and exports
```

### Using Scripts Directly

```bash
# Archive
python3 misc/xcode.py archive [platform] [--destination <dir>] [--show-in-organizer] [--ci]
# platform: ios, macos, tvos (default: ios)
# --destination: output directory (default: ./archives)
# --show-in-organizer: Save to Xcode's default location (~/Library/Developer/Xcode/Archives/) so it appears in Organizer

# Export
python3 misc/xcode.py export [archive_path] [export_options_plist] [destination] [--keep-archive] [--platform <iOS|macOS|tvOS>]
# --keep-archive: Keep the archive after export (default removes it)
# --platform: Optional label; when provided the exported IPA/PKG is renamed (e.g., KMReader-iOS.ipa)

# Build all platforms (archive + export)
python3 misc/xcode.py release [--show-in-organizer] [--skip-export] [--platform <ios|macos|tvos>]
# --show-in-organizer: Save archives to Xcode's default location
# --skip-export: Only create archives, skip export step

# Upload an exported artifact
python3 misc/xcode.py upload <artifact_path> <ios|macos|tvos>
```

## Files

- `xcode.py` - Unified build/run/archive/export/release/upload command entry
- `xcode_mcp.py` - Headless simulator/device interaction client for Xcode 27's official MCP bridge (`xcrun mcpbridge`); no `Simulator.app` required
- `exportOptions.plist.example` - Export configuration example file

## Headless Simulator Interaction (Xcode 27+)

`xcode_mcp.py` talks to `xcrun mcpbridge` over stdio so agents and scripts can inspect the UI hierarchy and synthesize taps/swipes using exact `hitPoint` coordinates:

```bash
# First time per machine: open the project to approve MCP access (system prompt)
python3 misc/xcode_mcp.py open-workspace "$PWD/KMReader.xcodeproj"

UDID=<simulator-udid>
KEY=$(python3 misc/xcode_mcp.py device-start "$UDID" "KMReader Verify")
python3 misc/xcode_mcp.py synth "$KEY" "" --activate com.everpcpc.Komga --grep Button
python3 misc/xcode_mcp.py synth "$KEY" "t 158 822" --activate com.everpcpc.Komga --grep Books
python3 misc/xcode_mcp.py device-stop "$KEY"
```

Run `python3 misc/xcode_mcp.py --help` or `schema <ToolName>` for all commands and official Xcode tools (`BuildProject`, `GetBuildLog`, `StringCatalogEdit`, etc.).

## Configuring Export Options

**Yes, you need to create and configure your own `exportOptions.plist` file.**

1. Copy the example file:
   ```bash
   cp misc/exportOptions.plist.example misc/exportOptions.plist
   ```

2. Edit `misc/exportOptions.plist` according to your distribution needs:
   - **Required**: `method` - Choose: `app-store`, `ad-hoc`, `enterprise`, or `development`
   - **Recommended**: `teamID` - Your Apple Developer Team ID (found in Xcode Preferences > Accounts)
   - **Optional**: `signingCertificate` - Specific certificate name (if not using Automatic Signing)
   - **Optional**: `provisioningProfiles` - Specific provisioning profiles (if not using Automatic Signing)

3. See `misc/EXPORT_OPTIONS_GUIDE.md` for detailed configuration examples and explanations.

## Output Directories

- Archives (custom): `./archives/` - Stores .xcarchive files when using default archive commands
- Archives (Organizer): `~/Library/Developer/Xcode/Archives/YYYY-MM-DD/` - When using `--show-in-organizer` flag, archives are saved here and appear in Xcode Organizer
- Exports: `./exports/` - Stores exported IPA/APP files

## Notes

- Archive uses Release configuration
- Release/export scripts rename outputs to `KMReader-<platform>.(ipa|pkg)` for stable file naming
- Scripts automatically handle code signing (if configured in the project)
- All output files include timestamps to prevent overwriting
- Use `--show-in-organizer` flag or `*-organizer` make targets to save archives to Xcode's default location, making them visible in Xcode Organizer (Window > Organizer)
