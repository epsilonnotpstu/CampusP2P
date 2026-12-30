import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  test('the bundled SQLite build supports encryption', () {
    final db = sqlite3.openInMemory();
    expect(db.select('PRAGMA cipher'), isNotEmpty);
    db.close();
  });
}
