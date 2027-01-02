import 'package:analyzer/dart/ast/ast.dart';
import 'package:bistre_lints/src/lint_rule.dart';

/// Prevents self-encoding Dart wire-mock tests (`_BinWriter` / `_BinBuf` / `BinWriter`)
/// and bans importing or constructing `GalleryGateway` in unit/widget tests outside
/// gallery/demo capture harnesses.
abstract final class ForbidTestWireEncodersRule {
  static const BistreLintCode code = BistreLintCode(
    'bistre_forbid_test_wire_encoders',
    'Low-signal test mock: hand-rolled binary wire encoder or GalleryGateway used outside gallery/demo tests.',
    correctionMessage: 'Test binary codecs over live Rust-produced bytes in ffi_roundtrip_test.dart and use RecordingStubGateway for widget tests (see AGENTS.md).',
  );

  static const Set<String> _bannedEncoderNames = <String>{
    '_BinWriter',
    '_BinBuf',
    'BinWriter',
  };

  /// True when [relPath] is a gallery/demo capture harness or shared test support helper.
  static bool isGalleryOrSupportPath(String relPath) {
    if (!relPath.startsWith('apps/bistre_app/test/')) return true;
    if (relPath.startsWith('apps/bistre_app/test/support/')) return true;
    final base = relPath.substring(relPath.lastIndexOf('/') + 1);
    return base.startsWith('gallery_') || base.startsWith('demo_capture_');
  }

  static bool isForbiddenImport(String? uri, String relPath) {
    if (uri == null || isGalleryOrSupportPath(relPath)) return false;
    return uri.endsWith('/gallery_gateway.dart') ||
        uri == 'gallery_gateway.dart';
  }

  static bool isForbiddenClassDecl(ClassDeclaration node, String relPath) {
    if (isGalleryOrSupportPath(relPath)) return false;
    return _bannedEncoderNames.contains(node.namePart.typeName.lexeme);
  }

  static bool isForbiddenCreation(String typeName, String relPath) {
    if (isGalleryOrSupportPath(relPath)) return false;
    return _bannedEncoderNames.contains(typeName) ||
        typeName == 'GalleryGateway';
  }
}
