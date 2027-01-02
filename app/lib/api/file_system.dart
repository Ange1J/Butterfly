import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:butterfly/api/save.dart';
import 'package:butterfly/cubits/settings.dart';
import 'package:butterfly/models/defaults.dart';
import 'package:butterfly_api/butterfly_api.dart';
import 'package:butterfly_api/butterfly_text.dart' as text;
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:idb_shim/idb.dart';
import 'package:lw_file_system/lw_file_system.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:synchronized/synchronized.dart';

import 'connection_encryption.dart';

export 'connection_encryption.dart';

Uint8List encodeNoteData(NoteData data) =>
    Uint8List.fromList(data.exportAsBytes());
NoteData decodeNoteData(Uint8List data) => .fromData(data);

Uint8List encodeNoteFile(NoteFile file) => file.data;
NoteFile decodeNoteFile(Uint8List data) => NoteFile(data);

const butterflySubDirectory = '/Linwood/Butterfly';

String? overrideButterflyDirectory;

Future<String> getButterflyDirectory({bool usePrefs = true}) async {
  var directory = overrideButterflyDirectory;
  if (directory != null) return directory;
  String? path;
  if (usePrefs) {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.containsKey('document_path')) {
      path = prefs.getString('document_path');
    }
  }
  if (path == '') {
    path = null;
  }
  if (path != null) {
    return path;
  }
  if (Platform.isAndroid) {
    path = (await getExternalStorageDirectory())?.path;
  }
  path ??= (await getApplicationDocumentsDirectory()).path;
  path = path.replaceAll('\\', '/');
  path += butterflySubDirectory;
  return path;
}

Future<String> Function(ExternalStorage? storage) _getRemoteDirectory(
  String subDirectory,
) => (storage) async {
  var path = await getButterflyDirectory(
    usePrefs:
        kIsWeb ||
        (!Platform.isAndroid && !Platform.isIOS) ||
        storage is! RemoteStorage,
  );
  if (storage != null) {
    path += '/Remotes/${storage.encodeIdentifier()}';
  }
  path += '/$subDirectory';
  return path;
};

Future<String> getButterflyDocumentsDirectory([ExternalStorage? storage]) =>
    _getRemoteDirectory('Documents')(storage);
typedef DocumentFileSystem = TypedDirectoryFileSystem<NoteFile>;
typedef TemplateFileSystem = TypedKeyFileSystem<NoteData>;
typedef PackFileSystem = TypedKeyFileSystem<NoteData>;
typedef DocumentStateFileSystem = TypedKeyFileSystem<PersistedDocumentState>;

typedef _UserPacksResult = ({
  List<FileSystemFile<NoteData>> files,
  bool complete,
});

class _InvalidatingPackFileSystem extends TypedKeyFileSystem<NoteData> {
  final String storageKey;
  final void Function(PackFileSystem system) onInvalidate;

  _InvalidatingPackFileSystem(
    super.fileSystem, {
    required super.config,
    required super.onEncode,
    required super.onDecode,
    super.onCreate,
    required this.storageKey,
    required this.onInvalidate,
  }) : super.raw();

  @override
  Future<void> updateFile(
    String key,
    NoteData data, {
    bool createOnly = false,
  }) async {
    try {
      await super.updateFile(key, data, createOnly: createOnly);
    } finally {
      onInvalidate(this);
    }
  }

  @override
  Future<void> deleteFile(String key) async {
    try {
      await super.deleteFile(key);
    } finally {
      onInvalidate(this);
    }
  }

  @override
  Future<void> reset() async {
    try {
      await super.reset();
    } finally {
      onInvalidate(this);
    }
  }

  @override
  Future<void> saveAbsolute(String path, Uint8List bytes) async {
    try {
      await super.saveAbsolute(path, bytes);
    } finally {
      onInvalidate(this);
    }
  }
}

const _documentStatesDirectory = 'DocumentStates';
final _contentKey = RegExp(r'^/content/[0-9a-f]{64}$');

bool isRemoteDocumentStateKey(String path) {
  const prefix = '/path/';
  if (!path.startsWith(prefix)) return _contentKey.hasMatch(path);
  final key = path.substring(prefix.length);
  try {
    // Older clients also encoded the connection name before the document path.
    final bytes = base64Url.decode(key);
    return base64Url.encode(bytes) == key && utf8.decode(bytes).contains(':/');
  } on FormatException {
    return false;
  }
}

bool _isStateChange(SyncOperation op) =>
    op.destination == null &&
    switch (op.type) {
      .update || .delete => isRemoteDocumentStateKey(op.path),
      .createDir => op.path == '/path' || op.path == '/content',
      .move => false,
    };

const kCorePackFileName = 'Core.bfly';

PackAssetLocation normalizeToolPresetLocation(PackAssetLocation location) =>
    location.namespace == kCorePackFileName
    ? PackAssetLocation(
        location.namespace,
        DocumentDefaults.normalizeToolPresetKey(location.key),
      )
    : location;

String getPackDisplayName(NoteData? pack, String fileName) {
  final displayName = pack?.name ?? pack?.getMetadata()?.name;
  if (displayName?.trim().isNotEmpty ?? false) return displayName!.trim();
  final normalized = fileName.split('/').last;
  return normalized.endsWith('.bfly')
      ? normalized.substring(0, normalized.length - '.bfly'.length)
      : normalized;
}

String? documentConnectionKey(ExternalStorage? storage) => switch (storage) {
  RemoteStorage() =>
    '${storage.connectionKey}:${storage.paths['documents'] ?? ''}',
  LocalStorage() => storage.getFullPath('documents'),
  null => null,
};

final passwordStorage = SecureStoragePasswordStorage();

Future<void> loadConnectionPasswords(Iterable<ExternalStorage> connections) =>
    Future.wait([
      for (final storage in connections.whereType<RemoteStorage>())
        passwordStorage.migrate(storage),
      connectionEncryptionPasswordStorage.preload(connections),
    ]);

Future<NoteData?> loadFileSystemNoteData(
  DocumentFileSystem documentSystem,
  FileSystemFile<NoteFile> file,
) async {
  try {
    final asset = await documentSystem.getAsset(file.location.path);
    if (asset is FileSystemFile<NoteFile>) {
      final data = asset.data == null
          ? null
          : loadConnectionNoteFile(documentSystem.storage, asset.data!);
      if (data?.isValid ?? false) return data;
    }
  } catch (_) {}
  final data = file.data == null
      ? null
      : loadConnectionNoteFile(documentSystem.storage, file.data!);
  return data?.isValid ?? false ? data : null;
}

Future<void> renameTemplate(
  TemplateFileSystem system,
  SettingsCubit settings,
  FavoriteLocation location,
  String name,
) async {
  name = name.trim();
  if (name.isEmpty) return;
  final source = location.path;
  // Use the latest template, not the snapshot displayed by the dialog.
  final original = await system.fileSystem.getFile(source);
  if (original == null) throw StateError('Missing template: $source');
  final template = system.onDecode(original);
  final metadata = template.getMetadata();
  if (metadata == null) throw FormatException('Invalid template: $source');
  if (metadata.name == name) return;
  final updated = template.setMetadata(metadata.copyWith(name: name));
  final target = system.convertNameToFileSystem(
    directory: location.toLocation().parent,
    name: name,
    suffix: '.bfly',
  );
  final remote = system.remoteSystem;
  final String created;
  if (remote == null) {
    created = await system.createFile(target, updated);
  } else {
    // A queued upload alone is not enough to safely remove the old key.
    created = await system.findAvailableKey(system.normalizePath(target));
    final data = system.onCreate?.call(updated) ?? updated;
    await remote.updateFile(
      created + system.config.keySuffix,
      system.onEncode(data),
      forceSync: true,
      createOnly: true,
    );
  }
  if (!listEquals(original, await system.fileSystem.getFile(source))) {
    throw StateError('Template changed during rename: $source');
  }
  await system.deleteFile(source);
  await settings.moveTemplateReferences(
    location,
    system.normalizeRelativePath(created),
  );
}

class ButterflyFileSystem {
  // ignore: unused_field
  final BuildContext _context;
  final SettingsCubit settingsCubit;
  final FileSystemConfig _documentConfig,
      _templateConfig,
      _packConfig,
      _documentStateConfig,
      _backupConfig;

  final _documentCache = <ExternalStorage?, DocumentFileSystem>{};
  final _templateCache = <ExternalStorage?, TemplateFileSystem>{};
  final _packEditLocks = Expando<Lock>();
  final _disabledPackSystems = Expando<bool>();
  final _packCache = <ExternalStorage?, PackFileSystem>{};
  final _userPacksCache = <PackFileSystem, List<FileSystemFile<NoteData>>>{};
  final _userPacksPending = <PackFileSystem, Future<_UserPacksResult>>{};
  final _coreAndUserPacksCache = <PackFileSystem, List<(String, NoteData)>>{};
  final _coreAndUserPacksPending =
      <PackFileSystem, Future<List<(String, NoteData)>>>{};
  final _toolPresetCache =
      <PackFileSystem, Map<PackAssetLocation, FutureOr<Tool?>>>{};
  final _toolPresetPackNames = <PackFileSystem, Map<String, String>>{};
  final _packSystemStorageKeys = <PackFileSystem, String>{};
  final _documentStateCache = <ExternalStorage?, DocumentStateFileSystem>{};
  final _backupCache = <ExternalStorage?, DirectoryFileSystem>{};
  StreamSubscription<ButterflySettings>? _settingsSubscription;
  final _documentClosed = StreamController<void>.broadcast();

  Stream<void> get onDocumentClosed => _documentClosed.stream;

  void notifyDocumentClosed() {
    if (!_documentClosed.isClosed) _documentClosed.add(null);
  }

  ButterflyFileSystem(this._context, this.settingsCubit)
    : _documentConfig = FileSystemConfig(
        passwordStorage: passwordStorage,
        storeName: 'documents',
        variant: 'documents',
        getDirectory: getButterflyDocumentsDirectory,
        scopeRemoteCache: true,
        database: _database,
        databaseVersion: _databaseVersion,
        onDatabaseUpgrade: _upgradeDatabase,
        getUnnamed: () {
          final pattern = settingsCubit.state.defaultFileName.trim();
          try {
            final resolved = resolveTemplateFileName(
              pattern.isEmpty ? kDefaultFileName : pattern,
              DateTime.now(),
            );
            return resolved.isEmpty ? FileSystemConfig.unnamedDate() : resolved;
          } on FormatException {
            return FileSystemConfig.unnamedDate();
          }
        },
      ),
      _templateConfig = FileSystemConfig(
        passwordStorage: passwordStorage,
        storeName: 'templates',
        variant: 'templates',
        getDirectory: _getRemoteDirectory('Templates'),
        scopeRemoteCache: true,
        database: _database,
        databaseVersion: _databaseVersion,
        onDatabaseUpgrade: _upgradeDatabase,
        defaultStorageKey: 'defaultTemplate',
      ),
      _packConfig = FileSystemConfig(
        passwordStorage: passwordStorage,
        storeName: 'packs',
        variant: 'packs',
        getDirectory: _getRemoteDirectory('Packs'),
        scopeRemoteCache: true,
        database: _database,
        databaseVersion: _databaseVersion,
        onDatabaseUpgrade: _upgradeDatabase,
        defaultStorageKey: 'defaultPack',
      ),
      _documentStateConfig = FileSystemConfig(
        passwordStorage: passwordStorage,
        storeName: 'documentstates',
        variant: 'documentstates',
        getDirectory: _getRemoteDirectory(_documentStatesDirectory),
        scopeRemoteCache: true,
        migrateFromRemoteRoot: (
          directory: _documentStatesDirectory,
          accepts: _isStateChange,
        ),
        database: _database,
        databaseVersion: _databaseVersion,
        onDatabaseUpgrade: _upgradeDatabase,
      ),
      _backupConfig = FileSystemConfig(
        passwordStorage: passwordStorage,
        storeName: 'backups',
        variant: 'backups',
        getDirectory: _getRemoteDirectory('Backups'),
        scopeRemoteCache: true,
        database: _database,
        databaseVersion: _databaseVersion,
        onDatabaseUpgrade: _upgradeDatabase,
      ) {
    _listenSettings();
  }

  void _listenSettings() {
    var previousState = settingsCubit.state;
    _settingsSubscription = settingsCubit.stream.listen((state) {
      if (state == previousState) return;
      final previousRemotes = previousState.connections.toSet();
      final currentRemotes = state.connections.toSet();
      final removedRemotes = previousRemotes.difference(currentRemotes);
      for (final remote in removedRemotes) {
        removeCachedFileSystem(remote);
      }
      final addedRemotes = currentRemotes.difference(previousRemotes);
      for (final remote in addedRemotes) {
        invalidatePackStorage(remote);
      }
      if (previousState.documentPath != state.documentPath) {
        removeCachedFileSystem(null);
      }
      if (previousState.inputConfiguration != state.inputConfiguration ||
          previousState.defaultRemote != state.defaultRemote) {
        invalidateToolPresets();
      }
      previousState = state;
    });
  }

  void dispose() {
    _documentClosed.close();
    _settingsSubscription?.cancel();
    _settingsSubscription = null;
    _documentCache.clear();
    _templateCache.clear();
    _packCache.clear();
    invalidatePacks();
    _documentStateCache.clear();
    _backupCache.clear();
  }

  factory ButterflyFileSystem.build(BuildContext context) =>
      ButterflyFileSystem(context, context.read<SettingsCubit>());

  static const _database = 'butterfly.db';
  static const _databaseVersion = 5;
  static Future<void> _upgradeDatabase(VersionChangeEvent event) async {
    final db = event.database;
    if (event.oldVersion < 1) {
      db.createObjectStore('documents');
    }
    if (event.oldVersion < 3) {
      db.createObjectStore('templates');
    }
    if (event.oldVersion < 4) {
      db.createObjectStore('packs');
      db.createObjectStore('documents-data');
    }
    if (event.oldVersion < 5) {
      db.createObjectStore('documentstates');
      db.createObjectStore('documentstates-data');
    }
    if (event.oldVersion < 2) {
      final txn = event.transaction;
      final store = txn.objectStore('documents');
      final cursor = store.openCursor();

      await Future.wait(
        await cursor.map<Future<dynamic>>((cursor) async {
          final doc = cursor.value as Map<dynamic, dynamic>;
          doc['type'] = 'document';
          await store.put(doc);
        }).toList(),
      );
    }

    if (event.oldVersion < 4) {
      final txn = event.transaction;
      var store = txn.objectStore('templates');
      var cursor = store.openCursor();
      await Future.wait(
        await cursor.map<Future<dynamic>>((cursor) async {
          final value = cursor.value;
          if (value is! Map) return value;
          var type = value['type'];
          if (type != 'document') return value;
          final data = utf8.encode(jsonEncode(value));
          return {'type': 'document', 'data': data};
        }).toList(),
      );
      var documentStore = txn.objectStore('documents');
      await Future.wait(
        await documentStore.openCursor().map<Future<dynamic>>((cursor) async {
          var doc = cursor.value as Map<dynamic, dynamic>;
          var data = doc['data'];
          if (data is! String) return;
          var path = cursor.key as String;
          var dataStore = txn.objectStore('documents-data');
          await dataStore.put(data, path);
          doc['data'] = null;
          await documentStore.put(doc, path);
        }).toList(),
      );
      await txn.completed;
    }
  }

  TypedDirectoryFileSystem<NoteFile> buildDocumentSystem([
    ExternalStorage? storage,
    bool forceRecreate = false,
  ]) {
    if (storage?.paths[_documentConfig.currentPathVariant] == '') {
      return DocumentFileSystem.disabled(_documentConfig);
    }
    if (!forceRecreate) {
      final cached = _documentCache[storage];
      if (cached != null) return cached;
    }
    final system = TypedDirectoryFileSystem<NoteFile>.build(
      _documentConfig,
      onEncode: encodeNoteFile,
      onDecode: decodeNoteFile,
      onCreate:
          storage is RemoteStorage && storage.isConnectionEncryptionEnabled
          ? (data) => addConnectionPasswordToNoteFile(storage, data)
          : null,
      storage: storage,
      useAndroidSaf: true,
    );
    _documentCache[storage] = system;
    return system;
  }

  ExternalStorage? _cacheAllStorage(ExternalStorage? storage, String variant) {
    if (storage is! RemoteStorage) {
      return storage;
    }
    return storage.copyWith.pinnedPaths.put(variant, ['/']);
  }

  TypedKeyFileSystem<NoteData> buildTemplateSystem([
    ExternalStorage? storage,
    bool forceRecreate = false,
  ]) {
    if (storage?.paths[_templateConfig.currentPathVariant] == '') {
      return TemplateFileSystem.disabled(_templateConfig);
    }
    if (!forceRecreate) {
      final cached = _templateCache[storage];
      if (cached != null) return cached;
    }
    final system = TypedKeyFileSystem.build(
      _templateConfig,
      onEncode: encodeNoteData,
      onDecode: (data) => decodeConnectionNoteData(storage, data),
      onCreate: (data) => addConnectionPasswordToNoteData(storage, data),
      storage: _cacheAllStorage(storage, _templateConfig.variant),
      useAndroidSaf: true,
    );
    _templateCache[storage] = system;
    return system;
  }

  String _storageKey(ExternalStorage? storage) => storage?.identifier ?? '';

  bool _isPackSystemDisabled(ExternalStorage? storage) =>
      storage?.paths[_packConfig.currentPathVariant] == '';

  TypedKeyFileSystem<NoteData> buildPackSystem([
    ExternalStorage? storage,
    bool forceRecreate = false,
  ]) {
    if (_isPackSystemDisabled(storage)) {
      final disabled = PackFileSystem.disabled(_packConfig);
      _disabledPackSystems[disabled] = true;
      return disabled;
    }
    final normalized = _cacheAllStorage(storage, _packConfig.variant);
    if (!forceRecreate) {
      final cached = _packCache[normalized];
      if (cached != null) return cached;
    } else {
      final previous = _packCache[normalized];
      if (previous != null) _invalidatePackSystem(previous);
    }
    final keySystem = KeyFileSystem.fromPlatform(
      _packConfig,
      storage: normalized,
      useAndroidSaf: true,
    );
    final system = _InvalidatingPackFileSystem(
      keySystem,
      config: _packConfig,
      onEncode: encodeNoteData,
      onDecode: (data) => decodeConnectionNoteData(storage, data),
      onCreate: (data) => addConnectionPasswordToNoteData(storage, data),
      storageKey: _storageKey(storage),
      onInvalidate: (system) {
        _invalidatePackSystem(system);
        invalidatePackStorage(storage);
      },
    );
    _packCache[normalized] = system;
    return system;
  }

  DocumentStateFileSystem buildDocumentStateSystem([
    ExternalStorage? storage,
    bool forceRecreate = false,
  ]) {
    final key = storage;
    if (!forceRecreate) {
      final cached = _documentStateCache[key];
      if (cached != null) return cached;
    }
    final variant = _documentStateConfig.currentPathVariant;
    if (storage is RemoteStorage && (storage.paths[variant] ?? '').isEmpty) {
      storage = storage.copyWith.paths.put(variant, _documentStatesDirectory);
    }
    final system = TypedKeyFileSystem.build(
      _documentStateConfig,
      onEncode: encodePersistedDocumentState,
      onDecode: decodePersistedDocumentState,
      storage: _cacheAllStorage(storage, _documentStateConfig.variant),
      useAndroidSaf: true,
    );
    _documentStateCache[key] = system;
    return system;
  }

  DirectoryFileSystem buildBackupSystem(
    ExternalStorage storage, {
    bool forceRecreate = false,
  }) {
    if (!forceRecreate) {
      final cached = _backupCache[storage];
      if (cached != null) return cached;
    }
    final backupStorage = storage.copyWith(
      paths: {...storage.paths, _backupConfig.variant: 'Backups'},
    );
    final system = DirectoryFileSystem.fromPlatform(
      _backupConfig,
      storage: backupStorage,
      useIsolates: true,
      useAndroidSaf: true,
    );
    _backupCache[storage] = system;
    return system;
  }

  DocumentFileSystem buildDefaultDocumentSystem({bool forceRecreate = false}) =>
      buildDocumentSystem(
        settingsCubit.state.getDefaultRemote(),
        forceRecreate,
      );

  Map<String, DocumentFileSystem> buildAllDocumentSystems({
    bool includeLocal = true,
    bool forceRecreate = false,
  }) {
    final map = <String, DocumentFileSystem>{};
    if (includeLocal) {
      map[''] = buildDocumentSystem(null, forceRecreate);
    }
    for (final remote in settingsCubit.state.connections) {
      map[remote.identifier] = buildDocumentSystem(remote, forceRecreate);
    }
    return map;
  }

  TemplateFileSystem buildDefaultTemplateSystem({bool forceRecreate = false}) =>
      buildTemplateSystem(
        settingsCubit.state.getDefaultRemote(),
        forceRecreate,
      );

  PackFileSystem buildDefaultPackSystem({bool forceRecreate = false}) =>
      buildPackSystem(settingsCubit.state.getDefaultRemote(), forceRecreate);

  Future<String> createPack(
    NoteData pack, {
    String? name,
    ExternalStorage? storage,
  }) async {
    final fallback = pack.name?.trim().isNotEmpty == true ? pack.name! : 'pack';
    var fileName = name?.trim().isNotEmpty == true ? name! : fallback;
    if (!fileName.endsWith('.bfly')) fileName = '$fileName.bfly';
    final fileSystem = buildPackSystem(storage);
    await fileSystem.initialize();
    try {
      await fileSystem.createFile(fileName, pack);
    } finally {
      _invalidatePackSystem(fileSystem);
      invalidatePackStorage(storage);
    }
    final files = await getUserPacks(storage);
    return files
            .where((file) => file.pathWithoutLeadingSlash == fileName)
            .firstOrNull
            ?.path ??
        fileName;
  }

  Future<_UserPacksResult> _loadUserPacks(PackFileSystem system) async {
    var complete = true;
    try {
      await system.initialize();
    } on NetworkException {
      if (system.remoteSystem == null) rethrow;
      complete = false;
    }
    final keys = await system.getKeys();
    if (system.remoteSystem case final remote? when !remote.isOnline) {
      complete = false;
    }
    final files = <FileSystemFile<NoteData>>[];
    for (final rawKey in keys) {
      try {
        final key = system.normalizePath(rawKey);
        final data = await system.getFile(key);
        if (data == null) {
          complete = false;
          continue;
        }
        files.add(
          FileSystemFile(
            AssetLocation(path: key, remote: system.storage?.identifier ?? ''),
            data: data,
          ),
        );
      } catch (_) {
        complete = false;
      }
    }
    if (system.remoteSystem case final remote? when !remote.isOnline) {
      complete = false;
    }
    return (files: files, complete: complete);
  }

  Future<_UserPacksResult> _getUserPacksEntry(
    PackFileSystem system,
    String storageKey,
  ) {
    final cached = _userPacksCache[system];
    if (cached != null) {
      return Future.value((files: cached, complete: true));
    }
    final pending = _userPacksPending[system];
    if (pending != null) return pending;

    _packSystemStorageKeys[system] = storageKey;
    late final Future<_UserPacksResult> loading;
    loading = _loadUserPacks(system).then(
      (result) {
        final frozen = List<FileSystemFile<NoteData>>.unmodifiable(
          result.files,
        );
        if (identical(_userPacksPending[system], loading)) {
          _userPacksPending.remove(system);
          if (result.complete) {
            _userPacksCache[system] = frozen;
          } else {
            _pruneStorageKey(system);
          }
        }
        return (files: frozen, complete: result.complete);
      },
      onError: (Object error, StackTrace stack) {
        if (identical(_userPacksPending[system], loading)) {
          _userPacksPending.remove(system);
          _pruneStorageKey(system);
        }
        Error.throwWithStackTrace(error, stack);
      },
    );
    _userPacksPending[system] = loading;
    return loading;
  }

  Future<List<FileSystemFile<NoteData>>> getUserPacks([
    ExternalStorage? storage,
  ]) {
    if (_isPackSystemDisabled(storage)) {
      return Future.value(const <FileSystemFile<NoteData>>[]);
    }
    final system = buildPackSystem(storage);
    final cached = _userPacksCache[system];
    if (cached != null) return Future.value(cached);
    return _getUserPacksEntry(
      system,
      _storageKey(storage),
    ).then((result) => result.files);
  }

  Future<List<FileSystemFile<NoteData>>> getUserPacksForSystem(
    PackFileSystem system,
  ) {
    if (_disabledPackSystems[system] == true) {
      return Future.value(const <FileSystemFile<NoteData>>[]);
    }
    final cached = _userPacksCache[system];
    if (cached != null) return Future.value(cached);
    final storageKey = system is _InvalidatingPackFileSystem
        ? system.storageKey
        : _packSystemStorageKeys[system] ??
              _storageKey(system.storage ?? system.remoteSystem?.storage);
    return _getUserPacksEntry(
      system,
      storageKey,
    ).then((result) => result.files);
  }

  Future<List<FileSystemFile<NoteData>>> getDefaultUserPacks() =>
      getUserPacks(settingsCubit.state.getDefaultRemote());

  Future<PackItem<T>?> findPack<T extends PackAsset>(
    NamedItem<T>? Function(NoteData) test, [
    ExternalStorage? storage,
  ]) async {
    for (final (name, pack) in await getCoreAndUserPacks(storage)) {
      final palette = test(pack);
      if (palette == null) continue;
      return palette.toPack(pack, name);
    }
    return null;
  }

  NoteData _userCorePack(NoteData? pack, NoteData core) {
    if (pack == null) {
      final empty = NoteData(Archive(), parent: core);
      final metadata = core.getMetadata();
      return metadata == null ? empty : empty.setMetadata(metadata);
    }
    final migrated = DocumentDefaults.migrateCoreToolPresets(pack);
    return NoteData(migrated.archive, state: migrated.state, parent: core);
  }

  Future<List<(String, NoteData)>> _buildCoreAndUserPacks(
    List<FileSystemFile<NoteData>> files,
  ) async {
    final corePack = await DocumentDefaults.getCorePack();
    final packs = <(String, NoteData)>[];
    (String, NoteData)? userCorePack;
    for (final file in files) {
      final pack = file.data!;
      final item = (file.pathWithoutLeadingSlash, pack);
      if (item.$1 == kCorePackFileName) {
        userCorePack = (item.$1, _userCorePack(pack, corePack));
      } else {
        packs.add(item);
      }
    }
    return List<(String, NoteData)>.unmodifiable([
      userCorePack ?? (kCorePackFileName, _userCorePack(null, corePack)),
      ...packs,
    ]);
  }

  Future<List<(String, NoteData)>> getCoreAndUserPacks([
    ExternalStorage? storage,
  ]) {
    if (_isPackSystemDisabled(storage)) {
      return _buildCoreAndUserPacks(const []);
    }
    final system = buildPackSystem(storage);
    final cached = _coreAndUserPacksCache[system];
    if (cached != null) return Future.value(cached);
    final pending = _coreAndUserPacksPending[system];
    if (pending != null) return pending;

    final storageKey = _storageKey(storage);
    _packSystemStorageKeys[system] = storageKey;
    late final Future<List<(String, NoteData)>> loading;
    loading = _getUserPacksEntry(system, storageKey)
        .then((entry) async {
          final packs = await _buildCoreAndUserPacks(entry.files);
          if (identical(_coreAndUserPacksPending[system], loading)) {
            _coreAndUserPacksPending.remove(system);
            if (entry.complete) {
              _coreAndUserPacksCache[system] = packs;
            } else {
              _pruneStorageKey(system);
            }
          }
          return packs;
        })
        .then(
          (packs) => packs,
          onError: (Object error, StackTrace stack) {
            if (identical(_coreAndUserPacksPending[system], loading)) {
              _coreAndUserPacksPending.remove(system);
              _pruneStorageKey(system);
            }
            Error.throwWithStackTrace(error, stack);
          },
        );
    _coreAndUserPacksPending[system] = loading;
    return loading;
  }

  Future<PackItem<text.TextStyleSheet>?> findDefaultStyleSheet([
    ExternalStorage? storage,
  ]) => findPack((pack) => pack.getNamedStyles().firstOrNull, storage);

  Future<PackItem<ColorPalette>?> findDefaultPalette([
    ExternalStorage? storage,
  ]) => findPack((pack) => pack.getNamedPalettes().firstOrNull, storage);

  Future<NoteData?> updatePack(
    PackAssetLocation location,
    NoteData? Function(NoteData existing) edit, {
    PackFileSystem? system,
  }) {
    // A pin, preset and component can all change the same archive.
    final defaultStorage = system == null
        ? settingsCubit.state.getDefaultRemote()
        : null;
    final store = system ?? buildPackSystem(defaultStorage);
    final fallbackStorageKey = system == null
        ? _storageKey(defaultStorage)
        : null;
    final lock = _packEditLocks[store] ??= Lock();
    return lock.synchronized(() async {
      await store.initialize();
      final existing = await store.getFile(location.namespace);
      final current = location.namespace == kCorePackFileName
          ? _userCorePack(existing, await DocumentDefaults.getCorePack())
          : existing;
      if (current == null) return null;
      final updated = edit(current);
      if (updated == null) return null;
      try {
        if (existing == null) {
          await store.createFile(location.namespace, updated);
        } else {
          await store.updateFile(location.namespace, updated);
        }
      } finally {
        _invalidatePackSystemAndStorage(
          store,
          fallbackStorageKey: fallbackStorageKey,
        );
      }
      return updated;
    });
  }

  /// Returns loaded presets synchronously and shares pending loads.
  FutureOr<Tool?> getToolPreset(PackAssetLocation location) {
    location = normalizeToolPresetLocation(location);
    final defaultRemote = settingsCubit.state.getDefaultRemote();
    if (_isPackSystemDisabled(defaultRemote)) {
      if (location.namespace != kCorePackFileName) return null;
      return DocumentDefaults.getCorePack().then(
        (corePack) => corePack.getToolPreset(location.key),
      );
    }
    final system = buildDefaultPackSystem();
    _packSystemStorageKeys[system] = _storageKey(defaultRemote);
    final cache = _toolPresetCache.putIfAbsent(system, () => {});
    if (cache.containsKey(location)) return cache[location];

    late final Future<Tool?> loading;
    loading = _loadToolPreset(system, location).then(
      (result) {
        if (identical(_toolPresetCache[system], cache) &&
            identical(cache[location], loading)) {
          cache[location] = result.$1;
          _toolPresetPackNames.putIfAbsent(
            system,
            () => {},
          )[location.namespace] = result.$2;
        }
        return result.$1;
      },
      onError: (Object error, StackTrace stack) {
        if (identical(cache[location], loading)) {
          cache.remove(location);
          if (cache.isEmpty && identical(_toolPresetCache[system], cache)) {
            _toolPresetCache.remove(system);
            _pruneStorageKey(system);
          }
        }
        Error.throwWithStackTrace(error, stack);
      },
    );
    cache[location] = loading;
    return loading;
  }

  String getToolPresetPackName(PackAssetLocation location) {
    if (_isPackSystemDisabled(settingsCubit.state.getDefaultRemote())) {
      return getPackDisplayName(null, location.namespace);
    }
    return _toolPresetPackNames[buildDefaultPackSystem()]?[location
            .namespace] ??
        getPackDisplayName(null, location.namespace);
  }

  Future<(Tool?, String)> _loadToolPreset(
    PackFileSystem system,
    PackAssetLocation location,
  ) async {
    NoteData? pack;
    final cachedUserPacks = _userPacksCache[system];
    if (cachedUserPacks != null) {
      final target = system.normalizeRelativePath(location.namespace);
      for (final file in cachedUserPacks) {
        if (file.pathWithoutLeadingSlash == target) {
          pack = file.data;
          break;
        }
      }
    } else {
      await system.initialize();
      pack = await system.getFile(location.namespace);
    }
    if (location.namespace == kCorePackFileName) {
      pack = _userCorePack(pack, await DocumentDefaults.getCorePack());
    }
    return (
      pack?.getToolPreset(location.key),
      getPackDisplayName(pack, location.namespace),
    );
  }

  @visibleForTesting
  int get debugPackCacheEntryCount => <PackFileSystem>{
    ..._userPacksCache.keys,
    ..._userPacksPending.keys,
    ..._coreAndUserPacksCache.keys,
    ..._coreAndUserPacksPending.keys,
    ..._toolPresetCache.keys,
    ..._toolPresetPackNames.keys,
    ..._packSystemStorageKeys.keys,
  }.length;

  void _pruneStorageKey(PackFileSystem system) {
    if (!_userPacksCache.containsKey(system) &&
        !_userPacksPending.containsKey(system) &&
        !_coreAndUserPacksCache.containsKey(system) &&
        !_coreAndUserPacksPending.containsKey(system) &&
        !_toolPresetCache.containsKey(system) &&
        !_toolPresetPackNames.containsKey(system)) {
      _packSystemStorageKeys.remove(system);
    }
  }

  void _invalidatePackSystem(PackFileSystem system) {
    _userPacksCache.remove(system);
    _userPacksPending.remove(system);
    _coreAndUserPacksCache.remove(system);
    _coreAndUserPacksPending.remove(system);
    _toolPresetCache.remove(system);
    _toolPresetPackNames.remove(system);
    _packSystemStorageKeys.remove(system);
  }

  void _invalidatePackStorageKey(String key) {
    final matching = _packSystemStorageKeys.entries
        .where((entry) => entry.value == key)
        .map((entry) => entry.key)
        .toList();
    for (final system in matching) {
      _invalidatePackSystem(system);
    }
  }

  void _invalidatePackSystemAndStorage(
    PackFileSystem system, {
    String? fallbackStorageKey,
  }) {
    final trackedKey = _packSystemStorageKeys[system];
    _invalidatePackSystem(system);
    final storageKey =
        trackedKey ??
        (system is _InvalidatingPackFileSystem
            ? system.storageKey
            : switch (system.storage ?? system.remoteSystem?.storage) {
                final storage? => _storageKey(storage),
                null => fallbackStorageKey,
              });
    if (storageKey != null) {
      _invalidatePackStorageKey(storageKey);
    }
  }

  void invalidatePackStorage(ExternalStorage? storage) {
    final normalized = _cacheAllStorage(storage, _packConfig.variant);
    final cached = _packCache[normalized];
    if (cached != null) {
      _invalidatePackSystem(cached);
    }
    _invalidatePackStorageKey(_storageKey(storage));
  }

  void invalidatePacks() {
    _userPacksCache.clear();
    _userPacksPending.clear();
    _coreAndUserPacksCache.clear();
    _coreAndUserPacksPending.clear();
    _toolPresetCache.clear();
    _toolPresetPackNames.clear();
    _packSystemStorageKeys.clear();
  }

  void invalidateToolPresets() {
    final affected = <PackFileSystem>{
      ..._toolPresetCache.keys,
      ..._toolPresetPackNames.keys,
    };
    _toolPresetCache.clear();
    _toolPresetPackNames.clear();
    for (final system in affected) {
      _pruneStorageKey(system);
    }
  }

  void removeCachedDocumentSystem(ExternalStorage? storage) {
    _documentCache.remove(storage);
  }

  void removeCachedTemplateSystem(ExternalStorage? storage) {
    _templateCache.remove(storage);
  }

  void removeCachedPackSystem(ExternalStorage? storage) {
    final normalized = _cacheAllStorage(storage, _packConfig.variant);
    final removed = _packCache.remove(normalized);
    if (removed != null) {
      _invalidatePackSystem(removed);
    }
    invalidatePackStorage(storage);
  }

  void removeCachedDocumentStateSystem(ExternalStorage? storage) {
    _documentStateCache.remove(storage);
  }

  void removeCachedBackupSystem(ExternalStorage? storage) {
    _backupCache.remove(storage);
  }

  void removeCachedFileSystem(ExternalStorage? storage) {
    removeCachedDocumentSystem(storage);
    removeCachedTemplateSystem(storage);
    removeCachedPackSystem(storage);
    removeCachedDocumentStateSystem(storage);
    removeCachedBackupSystem(storage);
  }
}
