// Dartia relay: the small service that turns a project into one runner job.
//
// It never runs the user's code. It stores the project, asks GitHub Actions for
// one run, hands the project to that run when it asks for it, and keeps the
// answer until the app collects it. The runner is a fresh virtual machine, so
// nothing a project does can reach the relay's own secrets.
//
// Environment:
//   GITHUB_TOKEN     a fine-grained token with Actions: write on the runner repo
//   GITHUB_REPO      owner/name of the runner repo
//   WORKFLOW_FILE    the workflow file name, e.g. runner.yml
//   WORKFLOW_REF     the branch to run from, default main
//   PORT             default 8080
//   CACHE_TTL_SECONDS  how long a saved answer may be reused, default 600
//   CACHE_ENABLED    "true" to answer a repeat of the same project from the
//                    saved answer, default false
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

const int maxBodyBytes = 4 * 1024 * 1024;
const int maxFileBytes = 1024 * 1024;
const int maxFiles = 40;
const int maxProjectBytes = 2 * 1024 * 1024;
const int maxPubspecBytes = 8 * 1024;
const int maxOutputBytes = 64 * 1024;
const int maxJobs = 200;

final String githubToken = Platform.environment['GITHUB_TOKEN'] ?? '';
final String githubRepo = Platform.environment['GITHUB_REPO'] ?? '';
final String workflowFile = Platform.environment['WORKFLOW_FILE'] ?? 'runner.yml';
final String workflowRef = Platform.environment['WORKFLOW_REF'] ?? 'main';
final int port = int.tryParse(Platform.environment['PORT'] ?? '') ?? 8080;
final int cacheTtlSeconds =
    int.tryParse(Platform.environment['CACHE_TTL_SECONDS'] ?? '') ?? 600;
final bool cacheEnabled =
    (Platform.environment['CACHE_ENABLED'] ?? 'false').toLowerCase() == 'true';

/// A run that happens here, in this container, instead of on a machine that has
/// to start first. The relay is already awake because someone asked it
/// something; a fresh Actions machine spends twenty seconds becoming ready, and
/// a run here takes about three.
final bool execLocal =
    (Platform.environment['EXEC_LOCAL'] ?? 'true').toLowerCase() != 'false';
final String dartBin =
    Platform.environment['DART_BIN'] ?? '/usr/lib/dart/bin/dart';
final String pubCache =
    Platform.environment['PUB_CACHE'] ?? '/opt/pub-cache';
final int execSeconds =
    int.tryParse(Platform.environment['EXEC_SECONDS'] ?? '') ?? 10;
final int execHeapMb =
    int.tryParse(Platform.environment['EXEC_HEAP_MB'] ?? '') ?? 200;
final String execUser = Platform.environment['EXEC_USER'] ?? 'nobody';
final String execGroup = Platform.environment['EXEC_GROUP'] ?? 'nogroup';

/// The compile cache: the kernel a project was compiled to, so the same code
/// run again is a run and not another compile. Only the compile is kept — the
/// answer is always produced by running the program — because what a program
/// prints is not decided by its source alone.
final bool compileCache =
    (Platform.environment['COMPILE_CACHE'] ?? 'true').toLowerCase() != 'false';
final String cacheDir =
    Platform.environment['CACHE_DIR'] ?? '/tmp/dartia-kernel-cache';
final int kernelTtlSeconds =
    int.tryParse(Platform.environment['COMPILE_CACHE_TTL_SECONDS'] ?? '') ??
    24 * 3600;
final int cacheMaxBytes =
    int.tryParse(Platform.environment['CACHE_MAX_BYTES'] ?? '') ??
    256 * 1024 * 1024;
final int cacheMaxEntries =
    int.tryParse(Platform.environment['CACHE_MAX_ENTRIES'] ?? '') ?? 40;

/// The Dart version the kernels were compiled with: a kernel is only good for
/// the compiler that made it, so the version is part of every key.
String? sdkVersion;

/// One run at a time: a free instance has half a gigabyte, and the relay has to
/// keep living in it. A second run waits its turn — a turn is about a second —
/// instead of taking the memory the first one is using.
const int maxLocalRuns = 1;
int localRuns = 0;
final List<Job> localQueue = <Job>[];

/// One project as the runner needs it.
class Project {
  Project({required this.entry, required this.pubspec, required this.files});

  final String entry;
  final String pubspec;
  final Map<String, String> files;

  /// The same project written the same way is the same key, so a repeat can be
  /// answered from the saved result.
  String get hash {
    final paths = files.keys.toList()..sort();
    final buffer = StringBuffer()
      ..write(entry)
      ..write('\u0000')
      ..write(pubspec);
    for (final path in paths) {
      buffer
        ..write('\u0000')
        ..write(path)
        ..write('\u0001')
        ..write(files[path]);
    }
    return _sha256Hex(utf8.encode(buffer.toString()));
  }
}

/// One run of one project, from the request to the answer.
class Job {
  Job({required this.id, required this.project, required this.createdAt});

  final String id;
  final Project project;
  final DateTime createdAt;
  String status = 'running';
  Map<String, Object?>? result;
  DateTime? finishedAt;
}

final Map<String, Job> jobs = <String, Job>{};
/// The package_config.json a pubspec resolved to, so a project that imports the
/// same packages does not resolve them again: on a small instance the resolution
/// is most of a run.
final Map<String, String> packageConfigs = <String, String>{};
const int maxPackageConfigs = 50;

final Map<String, ({Map<String, Object?> result, DateTime at})> saved =
    <String, ({Map<String, Object?> result, DateTime at})>{};

Future<void> main(List<String> arguments) async {
  if (arguments.contains('--selftest')) {
    // The hash is what makes a repeated project a cache hit, so it is checked
    // against the published value for "abc".
    const expected =
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad';
    final got = _sha256Hex(utf8.encode('abc'));
    stdout.writeln(got == expected ? 'sha256 ok' : 'sha256 WRONG: $got');
    exit(got == expected ? 0 : 1);
  }
  final server = await HttpServer.bind(InternetAddress.anyIPv4, port);
  stdout.writeln('dartia relay listening on $port');
  await for (final request in server) {
    unawaited(_handle(request));
  }
}

Future<void> _handle(HttpRequest request) async {
  try {
    final path = request.uri.path;
    if ((request.method == 'GET' || request.method == 'HEAD') &&
        path == '/health') {
      return _json(request.response, 200, {'ok': true});
    }
    if (request.method == 'POST' && path == '/run') {
      return await _startJob(request);
    }
    if (request.method == 'GET' && path.startsWith('/job/')) {
      return _handOutJob(request, path.substring('/job/'.length));
    }
    if (request.method == 'POST' && path.startsWith('/result/')) {
      return await _takeResult(request, path.substring('/result/'.length));
    }
    if (request.method == 'GET' && path.startsWith('/result/')) {
      return _readResult(request, path.substring('/result/'.length));
    }
    if (request.method == 'POST' && path == '/debug') {
      return await _startDebug(request);
    }
    if (path.startsWith('/debug/')) {
      return await _debugRoute(request, path.substring('/debug/'.length));
    }
    return _json(request.response, 404, {'error': 'no such path'});
  } on Object catch (error) {
    stderr.writeln('request failed: $error');
    try {
      return _json(request.response, 500, {'error': '$error'});
    } on Object {
      return;
    }
  }
}

/// The app asks for a run.
Future<void> _startJob(HttpRequest request) async {
  final body = await _readBody(request);
  if (body == null) return _json(request.response, 413, {'error': 'too big'});
  final Object? decoded;
  try {
    decoded = jsonDecode(body);
  } on FormatException {
    return _json(request.response, 400, {'error': 'not JSON'});
  }
  if (decoded is! Map) return _json(request.response, 400, {'error': 'not JSON'});
  final project = _projectFrom(decoded);
  if (project is String) {
    return _json(request.response, 400, {'error': project});
  }
  final parsed = project as Project;
  final hash = parsed.hash;

  if (cacheEnabled) {
    final hit = saved[hash];
    if (hit != null &&
        DateTime.now().difference(hit.at).inSeconds <= cacheTtlSeconds) {
      return _json(request.response, 200, {
        'status': 'done',
        'cached': true,
        'result': hit.result,
      });
    }
  }

  _trim();
  // The job's id is a secret nobody can guess: it is what the runner is given,
  // what the project is handed out by, and the nonce the answer must carry.
  // Without it a result cannot be posted, and there is no shared secret for
  // anyone to read off a screen.
  final id = _token();
  jobs[id] = Job(id: id, project: parsed, createdAt: DateTime.now());
  if (execLocal) {
    _startHere(jobs[id]!);
  } else {
    final dispatched = await _dispatch(id);
    if (dispatched != null) {
      jobs.remove(id);
      return _json(request.response, 502, {'error': dispatched});
    }
  }
  return _json(request.response, 202, {
    'status': 'running',
    'jobId': id,
    'cached': false,
  });
}

/// The runner asks for the project it was told to run.
void _handOutJob(HttpRequest request, String id) {
  final job = jobs[id];
  if (job == null) return _json(request.response, 404, {'error': 'no such job'});
  return _json(request.response, 200, {
    'entry': job.project.entry,
    'pubspec': job.project.pubspec,
    'files': [
      for (final entry in job.project.files.entries)
        {'path': entry.key, 'content': entry.value},
    ],
  });
}

/// The runner reports what happened.
Future<void> _takeResult(HttpRequest request, String id) async {
  final job = jobs[id];
  if (job == null) return _json(request.response, 404, {'error': 'no such job'});
  final body = await _readBody(request);
  if (body == null) return _json(request.response, 413, {'error': 'too big'});
  final Object? decoded;
  try {
    decoded = jsonDecode(body);
  } on FormatException {
    return _json(request.response, 400, {'error': 'not JSON'});
  }
  if (decoded is! Map) {
    return _json(request.response, 400, {'error': 'not JSON'});
  }
  final refusal = resultRefusal(job, decoded['nonce']);
  if (refusal != null) return _json(request.response, 403, {'error': refusal});
  final result = Map<String, Object?>.from(decoded)..remove('nonce');
  job
    ..status = 'done'
    ..result = result
    ..finishedAt = DateTime.now();
  saved[job.project.hash] = (result: result, at: DateTime.now());
  return _json(request.response, 200, {'ok': true});
}

/// The app asks whether its run is done.
void _readResult(HttpRequest request, String id) {
  final job = jobs[id];
  if (job == null) return _json(request.response, 404, {'error': 'no such job'});
  return _json(request.response, 200, {
    'status': job.status,
    'result': job.result,
    'seconds': DateTime.now().difference(job.createdAt).inSeconds,
  });
}

/// Starts a run in this container, or queues it behind the ones already going.
void _startHere(Job job) {
  if (localRuns >= maxLocalRuns) {
    localQueue.add(job);
    return;
  }
  localRuns++;
  unawaited(
    _runHere(job).whenComplete(() {
      localRuns--;
      if (localQueue.isNotEmpty) _startHere(localQueue.removeAt(0));
    }),
  );
}

/// Resolves the project's packages from the cache the image was built with, then
/// runs it as another user with a memory ceiling, a time limit and a cap on the
/// size of any file it writes.
///
/// The project never sees the relay's environment: the process is started
/// without it, under a user that cannot read this one's memory, so the token in
/// GITHUB_TOKEN is not something a project can reach.
Future<void> _runHere(Job job) async {
  Directory? dir;
  var keepFolder = false;
  try {
    dir = await Directory.systemTemp.createTemp('dartia-run-');
    final root = dir.path;
    for (final entry in job.project.files.entries) {
      final target = File('$root/${entry.key}');
      await target.parent.create(recursive: true);
      await target.writeAsString(entry.value);
    }
    await File('$root/pubspec.yaml').writeAsString(job.project.pubspec);

    final environment = <String, String>{
      'PATH': '/usr/lib/dart/bin:/usr/local/bin:/usr/bin:/bin',
      'HOME': root,
      'PUB_CACHE': pubCache,
      'TMPDIR': '/tmp',
    };

    final clock = Stopwatch()..start();
    if (job.project.pubspec.trim().isNotEmpty) {
      final known = packageConfigs[job.project.pubspec];
      if (known != null) {
        final tool = Directory('$root/.dart_tool');
        await tool.create(recursive: true);
        await File('${tool.path}/package_config.json').writeAsString(known);
      } else {
        // The cache the image was built with covers the common packages, so the
        // first try is offline and costs almost nothing. A package it does not
        // have is fetched the ordinary way instead of failing the run.
        var pub = await Process.run(
          dartBin,
          const ['pub', 'get', '--offline'],
          workingDirectory: root,
          environment: environment,
          includeParentEnvironment: false,
        ).timeout(const Duration(seconds: 60));
        if (pub.exitCode != 0) {
          pub = await Process.run(
            dartBin,
            const ['pub', 'get'],
            workingDirectory: root,
            environment: environment,
            includeParentEnvironment: false,
          ).timeout(const Duration(seconds: 60));
        }
        if (pub.exitCode != 0) {
          _finish(job, {
            'output': '',
            'error': '${pub.stdout}${pub.stderr}'.trim() + '\nPUBFAILED',
            'exitCode': 254,
            'truncated': false,
            'runner': 'relay',
          });
          return;
        }
        final config = File('$root/.dart_tool/package_config.json');
        if (await config.exists()) {
          if (packageConfigs.length >= maxPackageConfigs) packageConfigs.clear();
          packageConfigs[job.project.pubspec] = await config.readAsString();
        }
      }
    }
    final resolveMs = clock.elapsedMilliseconds;

    final key = await _cacheKey(job.project);
    final cached = key == null ? null : await _cacheHit(key);

    // The project runs as another user: same machine, different identity, so it
    // cannot read this process's memory or its environment. An empty EXEC_USER
    // runs it as the relay's own user, which is only for running the relay on a
    // laptop; the container sets it to nobody.
    final runuser = _runuserPath();
    final sandboxed = execUser.isNotEmpty && runuser != null;
    if (execUser.isNotEmpty && runuser == null) {
      _finish(job, {
        'output': '',
        'error': 'The relay has no runuser to drop privileges with, so it will '
            'not run a project as another user.',
        'exitCode': 1,
        'truncated': false,
        'runner': 'relay',
      });
      return;
    }
    if (sandboxed) {
      await Process.run('chown', ['-R', '$execUser:$execGroup', root]);
    }

    // A virtual-memory ulimit is not something the Dart VM survives: it maps
    // far more address space than it uses. The ceiling is put on the heap the
    // VM is allowed to grow instead, and the file-size and time limits stay.
    // The file is run directly rather than through `dart run`: the run command
    // asks pub whether the packages are still current, and pub writes into the
    // shared cache, which the project's user may not touch. A plain script is
    // resolved from the package_config.json that is already there.
    const script = r'ulimit -f 4096; '
        r'exec timeout --signal=KILL "${RUN_SECONDS}s" "$DART" '
        r'--old_gen_heap_size="$HEAP_MB" "$TARGET"';
    final runEnvironment = <String, String>{
      ...environment,
      'HEAP_MB': '$execHeapMb',
      'RUN_SECONDS': '$execSeconds',
      'DART': dartBin,
      'TARGET': cached ?? job.project.entry,
    };
    final process = sandboxed
        ? await Process.start(
            runuser,
            ['-u', execUser, '--', 'bash', '-c', script],
            workingDirectory: root,
            environment: runEnvironment,
            includeParentEnvironment: false,
          )
        : await Process.start(
            'bash',
            ['-c', script],
            workingDirectory: root,
            environment: runEnvironment,
            includeParentEnvironment: false,
          );

    final out = _Collector(maxOutputBytes);
    final err = _Collector(maxOutputBytes);
    final done = process.exitCode;
    process.stdout.listen(out.add);
    process.stderr.listen(err.add);
    var code = await done;
    var error = err.text;
    // A run that was stopped by a signal is the time limit, whether the shell
    // reported it as 137 or the process came back killed.
    if (code < 0 || code == 137 || code == 143) {
      code = 124;
      error = '$error\nThe program was stopped after $execSeconds seconds.'.trim();
    }
    _finish(job, {
      'output': out.text,
      'error': error,
      'exitCode': code,
      'truncated': out.overflow || err.overflow,
      'runner': 'relay',
    });
    stdout.writeln(
      'job ${job.id.substring(0, 8)}: packages ${resolveMs}ms, '
      'run ${clock.elapsedMilliseconds - resolveMs}ms, '
      'compile cache ${cached == null ? 'miss' : 'hit'}',
    );
    // A project that just ran is a project likely to be run again, so its
    // kernel is compiled now, in the background, while the answer is read. The
    // folder has to outlive this function for that: the compile reads it.
    if (cached == null &&
        key != null &&
        code != 254 &&
        code != 124 &&
        localRuns <= 1) {
      keepFolder = true;
      unawaited(_compileAndStore(root, key, job.project.entry));
    }
  } on Object catch (failure) {
    _finish(job, {
      'output': '',
      'error': 'The relay could not run the project: $failure',
      'exitCode': 1,
      'truncated': false,
      'runner': 'relay',
    });
  } finally {
    if (dir != null && !keepFolder) {
      try {
        await dir.delete(recursive: true);
      } on Object {
        // A file the program left behind that will not delete is not a reason
        // to lose the answer; the container is thrown away anyway.
      }
    }
  }
}

/// The key a project's kernel is stored under: everything that changes what the
/// compiler produces. The Dart version is part of it because a kernel is only
/// good for the compiler that made it; the entry, the pubspec and every file's
/// path and text are the rest.
Future<String?> _cacheKey(Project project) async {
  if (!compileCache) return null;
  final version = await _dartVersion();
  if (version == null) return null;
  final paths = project.files.keys.toList()..sort();
  final buffer = StringBuffer()
    ..write(version)
    ..write('\u0000')
    ..write(project.entry)
    ..write('\u0000')
    ..write(project.pubspec);
  for (final path in paths) {
    buffer
      ..write('\u0000')
      ..write(path)
      ..write('\u0001')
      ..write(project.files[path]);
  }
  return _sha256Hex(utf8.encode(buffer.toString()));
}

Future<String?> _dartVersion() async {
  if (sdkVersion != null) return sdkVersion;
  try {
    final result = await Process.run(dartBin, const ['--version'])
        .timeout(const Duration(seconds: 20));
    final text = '${result.stdout}${result.stderr}'.trim();
    sdkVersion = text.isEmpty ? null : text;
  } on Object {
    sdkVersion = null;
  }
  return sdkVersion;
}

/// The compiled kernel for [key], if one is there and still wanted. Touching it
/// marks it as the most recently used, which is what eviction goes by.
Future<String?> _cacheHit(String key) async {
  if (!compileCache) return null;
  final file = File('$cacheDir/$key.dill');
  try {
    if (!await file.exists()) return null;
    final stat = await file.stat();
    final age = DateTime.now().difference(stat.modified);
    if (age.inSeconds > kernelTtlSeconds) {
      await file.delete();
      return null;
    }
    await file.setLastModified(DateTime.now());
    return file.path;
  } on Object {
    return null;
  }
}

/// Compiles the project to a kernel and keeps it, then lets the folder go.
///
/// This runs after the answer is already sent: the run it belongs to never
/// waits for it. It is skipped while another run is going, because a free
/// instance has one tenth of a core and a compile would be taken out of that
/// run's time.
Future<void> _compileAndStore(String root, String key, String entry) async {
  final started = Stopwatch()..start();
  final temp = File('$cacheDir/.$key.tmp');
  try {
    await Directory(cacheDir).create(recursive: true);
    final result = await Process.run(
      dartBin,
      ['compile', 'kernel', entry, '-o', temp.path],
      workingDirectory: root,
      environment: <String, String>{
        'PATH': '/usr/lib/dart/bin:/usr/local/bin:/usr/bin:/bin',
        'HOME': root,
        'PUB_CACHE': pubCache,
        'TMPDIR': '/tmp',
      },
      includeParentEnvironment: false,
    ).timeout(const Duration(seconds: 120));
    if (result.exitCode != 0 || !await temp.exists()) {
      await _quietDelete(temp.path);
      return;
    }
    await temp.rename('$cacheDir/$key.dill');
    await _evict();
    stdout.writeln('compiled ${key.substring(0, 8)} in '
        '${started.elapsedMilliseconds}ms');
  } on Object catch (failure) {
    await _quietDelete(temp.path);
    stderr.writeln('could not keep a kernel for ${key.substring(0, 8)}: $failure');
  } finally {
    await _quietDeleteDir(root);
  }
}

/// Keeps the cache inside its size and count limits, oldest used first out.
Future<void> _evict() async {
  try {
    final entries = <({File file, DateTime used, int size})>[];
    await for (final item in Directory(cacheDir).list()) {
      if (item is! File || !item.path.endsWith('.dill')) continue;
      final stat = await item.stat();
      entries.add((file: item, used: stat.modified, size: stat.size));
    }
    entries.sort((a, b) => a.used.compareTo(b.used));
    var total = entries.fold<int>(0, (sum, entry) => sum + entry.size);
    var count = entries.length;
    final now = DateTime.now();
    for (final entry in entries) {
      final expired = now.difference(entry.used).inSeconds > kernelTtlSeconds;
      if (!expired && count <= cacheMaxEntries && total <= cacheMaxBytes) break;
      total -= entry.size;
      count -= 1;
      await _quietDelete(entry.file.path);
    }
  } on Object {
    // A cache that cannot be tidied is still a cache; nothing here is a reason
    // to fail a run.
  }
}

Future<void> _quietDelete(String path) async {
  try {
    final file = File(path);
    if (await file.exists()) await file.delete();
  } on Object {
    // Ignored on purpose: the caller is a cache.
  }
}

Future<void> _quietDeleteDir(String path) async {
  try {
    await Directory(path).delete(recursive: true);
  } on Object {
    // Ignored on purpose: the container is thrown away anyway.
  }
}

/// Where `runuser` lives. It is in /usr/sbin on Debian, which is not on the
/// PATH the relay runs with, so the path is found rather than assumed.
String? _runuserPath() {
  for (final path in const [
    '/usr/sbin/runuser',
    '/usr/bin/runuser',
    '/sbin/runuser',
  ]) {
    if (File(path).existsSync()) return path;
  }
  return null;
}

/// Records the answer, in the same shape the runner sends back.
void _finish(Job job, Map<String, Object?> result) {
  job
    ..status = 'done'
    ..result = result
    ..finishedAt = DateTime.now();
  if (cacheEnabled) {
    saved[job.project.hash] = (result: result, at: DateTime.now());
  }
}

/// Keeps the first [limit] bytes of a stream, and remembers that there was more.
class _Collector {
  _Collector(this.limit);

  final int limit;
  final BytesBuilder _bytes = BytesBuilder(copy: false);
  bool overflow = false;

  void add(List<int> chunk) {
    final room = limit - _bytes.length;
    if (room <= 0) {
      overflow = true;
      return;
    }
    if (chunk.length > room) {
      overflow = true;
      _bytes.add(chunk.sublist(0, room));
    } else {
      _bytes.add(chunk);
    }
  }

  String get text => utf8.decode(_bytes.takeBytes(), allowMalformed: true);
}

Future<String?> _dispatch(String id) async {
  if (githubToken.isEmpty || githubRepo.isEmpty) {
    return 'the relay has no GITHUB_TOKEN or GITHUB_REPO';
  }
  final client = HttpClient();
  try {
    final uri = Uri.https(
      'api.github.com',
      '/repos/$githubRepo/actions/workflows/$workflowFile/dispatches',
    );
    final request = await client.postUrl(uri);
    request.headers
      ..set(HttpHeaders.authorizationHeader, 'Bearer $githubToken')
      ..contentType = ContentType.json
      ..set(HttpHeaders.acceptHeader, 'application/vnd.github+json')
      ..set('X-GitHub-Api-Version', '2022-11-28');
    request.add(
      utf8.encode(
        jsonEncode({
          'ref': workflowRef,
          'inputs': {'job_id': id},
        }),
      ),
    );
    final response = await request.close();
    final text = await response.transform(utf8.decoder).join();
    if (response.statusCode == 401) {
      // The one failure that is not about the project: the relay's own token.
      return 'GitHub rejected the token in GITHUB_TOKEN (401 Bad credentials). '
          'It is wrong, expired, or was pasted with a space at the end: paste '
          'it again in the relay environment.';
    }
    if (response.statusCode == 403) {
      return 'The token in GITHUB_TOKEN cannot start a workflow on '
          '$githubRepo (403). Give it Actions: read and write on that '
          'repository.';
    }
    if (response.statusCode >= 300) {
      return 'GitHub answered ${response.statusCode}: ${text.trim()}';
    }
    return null;
  } on Object catch (error) {
    return 'could not reach GitHub: $error';
  } finally {
    client.close(force: true);
  }
}

Project? _validate(Map body) {
  final entry = body['entry'];
  final pubspec = body['pubspec'];
  final files = body['files'];
  if (entry is! String || entry.isEmpty) return null;
  if (pubspec is! String || utf8.encode(pubspec).length > maxPubspecBytes) {
    return null;
  }
  if (files is! List || files.isEmpty || files.length > maxFiles) return null;
  final map = <String, String>{};
  var total = 0;
  for (final file in files) {
    if (file is! Map) return null;
    final path = file['path'];
    final content = file['content'];
    if (path is! String || content is! String) return null;
    if (path.isEmpty || path.startsWith('/') || path.contains('..')) {
      return null;
    }
    final size = utf8.encode(content).length;
    if (size > maxFileBytes) return null;
    total += size;
    map[path] = content;
  }
  if (total > maxProjectBytes) return null;
  if (!map.containsKey(entry)) return null;
  return Project(entry: entry, pubspec: pubspec, files: map);
}

/// A [Project], or the sentence saying why the request was refused.
Object _projectFrom(Map body) {
  final project = _validate(body);
  if (project != null) return project;
  return 'a project needs an entry file, a pubspec under ${maxPubspecBytes ~/ 1024} KB, '
      'and 1 to $maxFiles files of at most ${maxFileBytes ~/ 1024} KB each, '
      'adding up to at most ${maxProjectBytes ~/ (1024 * 1024)} MB.';
}

/// Why an answer may not be taken for [job], or null when it may.
///
/// An answer is taken once, and only from the run that was given this job's
/// id: the id is the nonce, so a stranger cannot post a result for a job they
/// were never handed, and a second post cannot overwrite the first.
String? resultRefusal(Job? job, Object? nonce) {
  if (job == null) return 'no such job';
  if (job.status == 'done') return 'this job already has its answer';
  if (nonce is! String || nonce.isEmpty) return 'no nonce';
  if (nonce != job.id) return 'the nonce does not match this job';
  return null;
}

/// A token nobody can guess: 32 random bytes, written as hex.
String _token() {
  final random = Random.secure();
  final bytes = List<int>.generate(32, (_) => random.nextInt(256));
  return bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
}

Future<String?> _readBody(HttpRequest request) async {
  final builder = BytesBuilder(copy: false);
  await for (final chunk in request) {
    builder.add(chunk);
    if (builder.length > maxBodyBytes) return null;
  }
  return utf8.decode(builder.takeBytes(), allowMalformed: true);
}

/// Keeps the memory bounded: the oldest finished job goes first.
void _trim() {
  if (jobs.length < maxJobs) return;
  final finished = jobs.values.where((job) => job.status == 'done').toList()
    ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
  for (final job in finished.take(finished.length - maxJobs ~/ 2)) {
    jobs.remove(job.id);
  }
}

void _json(HttpResponse response, int status, Map<String, Object?> body) {
  response
    ..statusCode = status
    ..headers.contentType = ContentType.json
    ..write(jsonEncode(body));
  unawaited(response.close());
}

String _sha256Hex(List<int> bytes) {
  // A small SHA-256, so the relay needs no packages at all.
  const k = <int>[
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
    0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
    0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
    0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
    0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
    0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
    0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
    0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
    0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
  ];
  var h0 = 0x6a09e667, h1 = 0xbb67ae85, h2 = 0x3c6ef372, h3 = 0xa54ff53a;
  var h4 = 0x510e527f, h5 = 0x9b05688c, h6 = 0x1f83d9ab, h7 = 0x5be0cd19;
  final message = List<int>.of(bytes)..add(0x80);
  while (message.length % 64 != 56) {
    message.add(0);
  }
  final bitLength = bytes.length * 8;
  for (var i = 7; i >= 0; i--) {
    message.add((bitLength >> (i * 8)) & 0xff);
  }
  int rotr(int x, int n) => ((x >> n) | (x << (32 - n))) & 0xffffffff;
  for (var chunk = 0; chunk < message.length; chunk += 64) {
    final w = List<int>.filled(64, 0);
    for (var i = 0; i < 16; i++) {
      final base = chunk + i * 4;
      w[i] = (message[base] << 24) |
          (message[base + 1] << 16) |
          (message[base + 2] << 8) |
          message[base + 3];
    }
    for (var i = 16; i < 64; i++) {
      final s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
      final s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }
    var a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7;
    for (var i = 0; i < 64; i++) {
      final s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      final ch = (e & f) ^ ((~e) & g);
      final t1 = (h + s1 + ch + k[i] + w[i]) & 0xffffffff;
      final s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final t2 = (s0 + maj) & 0xffffffff;
      h = g;
      g = f;
      f = e;
      e = (d + t1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (t1 + t2) & 0xffffffff;
    }
    h0 = (h0 + a) & 0xffffffff;
    h1 = (h1 + b) & 0xffffffff;
    h2 = (h2 + c) & 0xffffffff;
    h3 = (h3 + d) & 0xffffffff;
    h4 = (h4 + e) & 0xffffffff;
    h5 = (h5 + f) & 0xffffffff;
    h6 = (h6 + g) & 0xffffffff;
    h7 = (h7 + h) & 0xffffffff;
  }
  return [
    h0, h1, h2, h3, h4, h5, h6, h7,
  ].map((value) => value.toRadixString(16).padLeft(8, '0')).join();
}

// ---------------------------------------------------------------------------
// Debug sessions
//
// A run answers once and is gone. A debug session is the same project kept
// alive, with the Dart VM service on a loopback port, so the app can stop on a
// line, step, and read the stack. The process runs as its own user, in its own
// folder, with an environment of four variables: it can read neither another
// project's files nor this service's own credentials.
// ---------------------------------------------------------------------------

final String debugUser = Platform.environment['DEBUG_USER'] ?? 'debugger';
final int debugSeconds =
    int.tryParse(Platform.environment['DEBUG_SECONDS'] ?? '') ?? 180;
final int debugIdleSeconds =
    int.tryParse(Platform.environment['DEBUG_IDLE_SECONDS'] ?? '') ?? 60;

/// One session at a time: the instance has half a gigabyte, and a debugger that
/// has to share it with another debugger is two slow debuggers.
DebugSession? debugSession;

class DebugSession {
  DebugSession({
    required this.id,
    required this.dir,
    required this.process,
    required this.servicePort,
    required this.serviceToken,
    required this.user,
  }) {
    wallClock = Timer(Duration(seconds: debugSeconds), () {
      unawaited(close('the session reached its ${debugSeconds}s limit'));
    });
    idleClock = Timer.periodic(const Duration(seconds: 5), (_) {
      if (DateTime.now().difference(lastTouched).inSeconds >= debugIdleSeconds) {
        unawaited(close('nothing happened for ${debugIdleSeconds}s'));
      }
    });
  }

  final String id;
  final Directory dir;
  final Process process;
  /// Known once the VM has printed where it listens.
  int servicePort;
  String serviceToken;
  final String user;

  final List<WebSocket> outputClients = <WebSocket>[];
  final StringBuffer output = StringBuffer();
  Timer? wallClock;
  Timer? idleClock;
  DateTime lastTouched = DateTime.now();
  bool closed = false;

  void touch() => lastTouched = DateTime.now();

  void note(String text) {
    if (output.length < maxOutputBytes) output.write(text);
    for (final client in outputClients) {
      try {
        client.add(text);
      } on Object {
        // A client that went away is dropped by its own onDone.
      }
    }
  }

  Future<void> close(String reason) async {
    if (closed) return;
    closed = true;
    wallClock?.cancel();
    idleClock?.cancel();
    if (identical(debugSession, this)) debugSession = null;
    stdout.writeln('debug ${id.substring(0, 8)} closed: $reason');
    for (final client in outputClients) {
      try {
        await client.close(WebSocketStatus.normalClosure, reason);
      } on Object {
        // already gone
      }
    }
    outputClients.clear();
    try {
      process.kill(ProcessSignal.sigkill);
    } on Object {
      // already dead
    }
    await _quietDeleteDir(dir.path);
  }
}

Future<void> _startDebug(HttpRequest request) async {
  if (debugSession != null) {
    return _json(request.response, 429, {
      'error': 'a debug session is already open; close it first',
    });
  }
  final body = await _readBody(request);
  if (body == null) return _json(request.response, 413, {'error': 'too big'});
  final Object? decoded;
  try {
    decoded = jsonDecode(body);
  } on FormatException {
    return _json(request.response, 400, {'error': 'not JSON'});
  }
  if (decoded is! Map) return _json(request.response, 400, {'error': 'not JSON'});
  final project = _projectFrom(decoded);
  if (project is String) {
    return _json(request.response, 400, {'error': project});
  }
  final parsed = project as Project;

  Directory? dir;
  try {
    dir = await Directory.systemTemp.createTemp('dartia-debug-');
    final root = dir.path;
    for (final entry in parsed.files.entries) {
      final target = File('$root/${entry.key}');
      await target.parent.create(recursive: true);
      await target.writeAsString(entry.value);
    }
    await File('$root/pubspec.yaml').writeAsString(parsed.pubspec);

    final environment = <String, String>{
      'PATH': '/usr/lib/dart/bin:/usr/local/bin:/usr/bin:/bin',
      'HOME': root,
      'PUB_CACHE': pubCache,
      'TMPDIR': '/tmp',
    };
    if (parsed.pubspec.trim().isNotEmpty) {
      final known = packageConfigs[parsed.pubspec];
      if (known != null) {
        final tool = Directory('$root/.dart_tool');
        await tool.create(recursive: true);
        await File('${tool.path}/package_config.json').writeAsString(known);
      } else {
        await Process.run(
          dartBin,
          const ['pub', 'get', '--offline'],
          workingDirectory: root,
          environment: environment,
          includeParentEnvironment: false,
        ).timeout(const Duration(seconds: 60));
      }
    }

    final runuser = _runuserPath();
    final asUser = debugUser.isNotEmpty && runuser != null;
    if (debugUser.isNotEmpty && runuser == null) {
      await _quietDeleteDir(root);
      return _json(request.response, 500, {
        'error': 'the relay has no runuser, so it will not start a debugger as '
            'another user',
      });
    }
    if (asUser) {
      // The folder belongs to the debugger's own user, and only that user may
      // look inside it.
      await Process.run('chown', ['-R', '$debugUser:$debugUser', root]);
      await Process.run('chmod', ['700', root]);
    }

    const script = r'ulimit -f 4096; exec "$DART" '
        r'--old_gen_heap_size="$HEAP_MB" '
        r'--enable-vm-service=0 --pause-isolates-on-start "$TARGET"';
    final runEnvironment = <String, String>{
      ...environment,
      'HEAP_MB': '$execHeapMb',
      'DART': dartBin,
      'TARGET': parsed.entry,
    };
    final process = asUser
        ? await Process.start(
            runuser,
            ['-u', debugUser, '--', 'bash', '-c', script],
            workingDirectory: root,
            environment: runEnvironment,
            includeParentEnvironment: false,
          )
        : await Process.start(
            'bash',
            ['-c', script],
            workingDirectory: root,
            environment: runEnvironment,
            includeParentEnvironment: false,
          );

    // The service line names the loopback port and the token that guards it.
    final service = Completer<RegExpMatch>();
    final early = StringBuffer();
    void scan(String text) {
      early.write(text);
      final match = RegExp(r'http://127\.0\.0\.1:(\d+)/([^/\s]+)/')
          .firstMatch(early.toString());
      if (match != null && !service.isCompleted) service.complete(match);
    }

    final id = _token();
    final session = DebugSession(
      id: id,
      dir: dir,
      process: process,
      servicePort: 0,
      serviceToken: '',
      user: debugUser,
    );
    process.stdout.listen((data) {
      final text = utf8.decode(data, allowMalformed: true);
      scan(text);
      session.note(text);
    });
    process.stderr.listen((data) {
      final text = utf8.decode(data, allowMalformed: true);
      scan(text);
      session.note(text);
    });
    unawaited(process.exitCode.then((code) {
      session.note('\n[the program exited with $code]\n');
      unawaited(session.close('the program exited with $code'));
    }));

    final match = await service.future.timeout(
      const Duration(seconds: 25),
      onTimeout: () => throw StateError('the VM service did not start'),
    );
    session.servicePort = int.parse(match.group(1)!);
    session.serviceToken = match.group(2)!;
    debugSession = session;

    return _json(request.response, 200, {
      'sessionId': id,
      'ws': '/debug/$id/ws',
      'output': '/debug/$id/out',
      'stdin': '/debug/$id/stdin',
      'seconds': debugSeconds,
      'idleSeconds': debugIdleSeconds,
    });
  } on Object catch (failure) {
    if (dir != null) await _quietDeleteDir(dir.path);
    return _json(request.response, 500, {'error': 'could not start: $failure'});
  }
}

Future<void> _debugRoute(HttpRequest request, String rest) async {
  final slash = rest.indexOf('/');
  final id = slash == -1 ? rest : rest.substring(0, slash);
  final action = slash == -1 ? '' : rest.substring(slash + 1);
  final session = debugSession;
  if (session == null || session.id != id) {
    return _json(request.response, 404, {'error': 'no such debug session'});
  }
  session.touch();
  switch (action) {
    case 'ws':
      return await _proxyToService(request, session);
    case 'out':
      return await _attachOutput(request, session);
    case 'stdin':
      final body = await _readBody(request);
      if (body == null) return _json(request.response, 413, {'error': 'too big'});
      stderr.writeln('debug ${id.substring(0, 8)}: stdin ${body.length} bytes');
      session.process.stdin.add(utf8.encode(body));
      await session.process.stdin.flush();
      return _json(request.response, 200, {'wrote': body.length});
    case '':
      if (request.method == 'DELETE') {
        await session.close('the app closed it');
        return _json(request.response, 200, {'closed': true});
      }
      return _json(request.response, 200, {
        'sessionId': session.id,
        'seconds': debugSeconds,
        'idleSeconds': debugIdleSeconds,
        'user': session.user,
      });
    default:
      return _json(request.response, 404, {'error': 'no such path'});
  }
}

/// The app's JSON-RPC, carried straight through to the VM service. The token
/// stays here: the app never sees the loopback port or the code that guards it.
Future<void> _proxyToService(HttpRequest request, DebugSession session) async {
  final client = await WebSocketTransformer.upgrade(request);
  final WebSocket upstream;
  try {
    upstream = await WebSocket.connect(
      'ws://127.0.0.1:${session.servicePort}/${session.serviceToken}/ws',
    );
  } on Object catch (failure) {
    await client.close(WebSocketStatus.internalServerError, '$failure');
    return;
  }
  // `done` is watched as well as the stream: a client that connects and closes
  // in the same breath can be gone before the listener is attached, and a
  // session left behind holds the relay's one slot.
  unawaited(client.done.then((_) => session.close('the app disconnected')));
  client.listen(
    (data) {
      session.touch();
      upstream.add(data);
    },
    onDone: () => unawaited(session.close('the app closed the connection')),
    onError: (_) => unawaited(session.close('the app connection failed')),
    cancelOnError: true,
  );
  upstream.listen(
    (data) {
      session.touch();
      client.add(data);
    },
    onDone: () {
      unawaited(client.close());
      unawaited(session.close('the VM service closed'));
    },
    onError: (_) => unawaited(session.close('the VM service failed')),
    cancelOnError: true,
  );
}

/// What the program prints, as it prints it, on its own connection so the
/// JSON-RPC stream stays clean.
Future<void> _attachOutput(HttpRequest request, DebugSession session) async {
  final client = await WebSocketTransformer.upgrade(request);
  if (session.output.isNotEmpty) client.add(session.output.toString());
  session.outputClients.add(client);
  unawaited(client.done.then((_) => session.outputClients.remove(client)));
  client.listen(
    (_) => session.touch(),
    onDone: () => session.outputClients.remove(client),
    onError: (_) => session.outputClients.remove(client),
    cancelOnError: true,
  );
}
