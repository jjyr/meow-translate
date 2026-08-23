import 'package:path/path.dart' as path;

enum BookFormat {
  epub,
  mobi,
  azw3,
  pdf;

  static BookFormat? fromPath(String filePath) {
    final extension = path.extension(filePath).toLowerCase();
    return switch (extension) {
      '.epub' => BookFormat.epub,
      '.mobi' => BookFormat.mobi,
      '.azw3' => BookFormat.azw3,
      '.pdf' => BookFormat.pdf,
      _ => null,
    };
  }

  String get extension => '.$name';

  bool get requiresCalibre => this != BookFormat.epub;

  /// Converting a reflowable EPUB back to fixed-layout PDF destroys the text
  /// flow, so PDF input always produces EPUB output.
  bool get canPreserveSourceFormat => this != BookFormat.pdf;
}
