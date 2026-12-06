import 'package:flutter_test/flutter_test.dart';
import 'package:localdrop/node/models.dart';
import 'package:localdrop/platform/open_file.dart';
import 'package:localdrop/ui/job_details.dart';

JobFile _f(int i, String path, [FileState state = FileState.done]) =>
    JobFile(index: i, path: path, size: 1, state: state);

void main() {
  test('APKs are recognised by their extension', () {
    expect(isApk('app-release.APK'), isTrue);
    expect(isApk('photo.jpg'), isFalse);
  });

  test('received paths match done files by index', () {
    final files = [
      _f(2, 'b.jpg'),
      _f(0, 'dir/a.mp4'),
      _f(1, 'skip.txt', FileState.failed),
    ];
    expect(landedPaths(files, ['/in/dir/a.mp4', '/in/b (1).jpg']), {
      0: '/in/dir/a.mp4',
      2: '/in/b (1).jpg',
    });
  });

  test('without one path per done file, they match by the end of the path', () {
    final files = [_f(0, 'dir/a.mp4'), _f(1, 'b.jpg'), _f(2, 'c.apk')];
    expect(landedPaths(files, [r'C:\in\dir\a.mp4', r'C:\in\c.apk']), {
      0: r'C:\in\dir\a.mp4',
      2: r'C:\in\c.apk',
    });
  });
}
