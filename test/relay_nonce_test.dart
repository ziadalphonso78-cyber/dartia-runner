import 'package:test/test.dart';

import '../relay.dart';

Job jobOf(String id) => Job(
  id: id,
  project: Project(
    entry: 'main.dart',
    pubspec: 'name: x\n',
    files: <String, String>{'main.dart': 'void main() {}'},
  ),
  createdAt: DateTime(2026),
);

void main() {
  group('an answer is taken once, from the run that was handed the job', () {
    test('a running job with its own nonce is accepted', () {
      expect(resultRefusal(jobOf('abc123'), 'abc123'), isNull);
    });

    test('a job that is not there is refused', () {
      expect(resultRefusal(null, 'abc123'), 'no such job');
    });

    test('a nonce that is not the job id is refused', () {
      expect(
        resultRefusal(jobOf('abc123'), 'abc124'),
        'the nonce does not match this job',
      );
    });

    test('a missing or empty nonce is refused', () {
      expect(resultRefusal(jobOf('abc123'), null), 'no nonce');
      expect(resultRefusal(jobOf('abc123'), ''), 'no nonce');
      expect(resultRefusal(jobOf('abc123'), 12), 'no nonce');
    });

    test('a second answer cannot overwrite the first', () {
      final job = jobOf('abc123')
        ..status = 'done'
        ..result = <String, Object?>{'output': 'first'};
      expect(resultRefusal(job, 'abc123'), 'this job already has its answer');
      expect(job.result!['output'], 'first');
    });
  });
}
