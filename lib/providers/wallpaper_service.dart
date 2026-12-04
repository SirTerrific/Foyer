/*
 * FLauncher
 * Copyright (C) 2021  Étienne Fesser
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program.  If not, see <https://www.gnu.org/licenses/>.
 */

import 'dart:io';
import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:flauncher/flauncher_channel.dart';
import 'package:flauncher/gradients.dart';
import 'package:flauncher/providers/bing_wallpaper.dart';
import 'package:flauncher/providers/reddit_slideshow.dart';
import 'package:flauncher/providers/settings_service.dart';
import 'package:flauncher/providers/unsplash_slideshow.dart';
import 'package:flutter/cupertino.dart';
import 'package:path_provider/path_provider.dart';

/// True when there is no cached image, it was deleted since start-up (cache
/// pruned or cleared), or it is older than [interval]. Never throws.
@visibleForTesting
bool isWallpaperDueForChange(File? file, Duration interval, {DateTime? now}) {
  if (file == null) return true;
  try {
    return (now ?? DateTime.now()).difference(file.lastModifiedSync()) >= interval;
  } on FileSystemException {
    return true;
  }
}

class WallpaperService extends ChangeNotifier {
  final SettingsService _settingsService;
  final FLauncherChannel _channel = FLauncherChannel();

  late File _wallpaperFile;
  late File _wallpaperDayFile;
  late File _wallpaperNightFile;
  late File _wallpaperVideoFile;
  late File _wallpaperDayVideoFile;
  late File _wallpaperNightVideoFile;
  bool _initialized = false;
  Timer? _timer;
  int _wallpaperRevision = 0;
  String? _lastVideoPath;

  late UnsplashSlideshow _slideshow;
  Timer? _slideshowTimer;
  final Random _random = Random();
  File? _slideshowFile;

  late RedditSlideshow _redditSlideshow;
  Timer? _redditTimer;
  Timer? _redditDebounce;
  File? _redditFile;

  static const Duration redditConfigDebounce = Duration(seconds: 3);

  late BingWallpaper _bing;
  Timer? _bingTimer;
  File? _bingFile;
  bool _bingBusy = false;

  /// How often the image of the day is checked while auto-daily is on.
  static const Duration bingCheckInterval = Duration(hours: 1);

  /// Copyright line to display while the Bing wallpaper is on screen.
  String? get bingWallpaperCredit =>
      _settingsService.bingWallpaperEnabled && _bingFile != null ? _settingsService.bingCurrentCopyright : null;

  /// Credit to display while the Reddit wallpaper is on screen.
  String? get redditWallpaperCredit {
    if (!_settingsService.redditWallpaperEnabled || _redditFile == null) return null;
    final sub = _settingsService.redditCurrentSubreddit;
    final author = _settingsService.redditCurrentAuthor;
    if (sub != null && sub.isNotEmpty) {
      if (author != null && author.isNotEmpty) {
        return "r/$sub • u/$author";
      }
      return "r/$sub";
    }
    return _settingsService.redditCurrentTitle;
  }

  String? get redditWallpaperTitle =>
      _settingsService.redditWallpaperEnabled && _redditFile != null ? _settingsService.redditCurrentTitle : null;

  /// Photographer credit to display while the Unsplash slideshow is on screen.
  String? get slideshowAuthor =>
      _settingsService.unsplashSlideshowEnabled && _slideshowFile != null ? _settingsService.unsplashAuthor : null;

  ImageProvider? _wallpaper;
  int get wallpaperRevision => _wallpaperRevision;

  ImageProvider? get wallpaper => _wallpaper;

  File? get wallpaperVideoFile {
    final f = _resolveActiveVideoFile();
    return f != null && f.existsSync() ? f : null;
  }

  FLauncherGradient get gradient => FLauncherGradients.all.firstWhere(
    (gradient) => gradient.uuid == _settingsService.gradientUuid,
    orElse: () => FLauncherGradients.saintPetersburg,
  );

  WallpaperService(this._settingsService) : _wallpaper = null {
    _settingsService.addListener(_onSettingsChanged);
    _init();
  }

  bool _lastTimeBasedEnabled = false;
  // Slideshow settings that require restarting its timer when they change.
  (bool, int) _lastSlideshowConfig = (false, 0);
  (bool, int) get _slideshowConfig =>
      (_settingsService.unsplashSlideshowEnabled, _settingsService.unsplashIntervalMinutes);

  // Subreddits are joined into one String: a record compares a List by
  // identity, and getStringList returns a new List on every call, so the
  // config would always look "changed".
  (bool, int, String, String) _lastRedditConfig = (false, 0, '', '');
  (bool, int, String, String) get _redditConfig => (
    _settingsService.redditWallpaperEnabled,
    _settingsService.redditIntervalMinutes,
    _settingsService.redditSubreddits.join(','),
    _settingsService.redditSort,
  );

  (bool, bool, String) _lastBingConfig = (false, true, '');
  (bool, bool, String) get _bingConfig =>
      (_settingsService.bingWallpaperEnabled, _settingsService.bingAutoDaily, _settingsService.bingMarket);

  void _onSettingsChanged() {
    final enabled = _settingsService.timeBasedWallpaperEnabled;
    if (enabled != _lastTimeBasedEnabled) {
      _lastTimeBasedEnabled = enabled;
      _updateTimerState();
      _updateWallpaper();
    }
    if (_initialized && _slideshowConfig != _lastSlideshowConfig) {
      _lastSlideshowConfig = _slideshowConfig;
      _updateSlideshowState();
      _updateWallpaper(force: true);
    }
    if (_initialized && _redditConfig != _lastRedditConfig) {
      _lastRedditConfig = _redditConfig;
      // Debounce while enabled so toggling several subreddits in a row triggers
      // a single fetch instead of one per change.
      _redditDebounce?.cancel();
      if (_settingsService.redditWallpaperEnabled) {
        _redditDebounce = Timer(redditConfigDebounce, _updateRedditState);
      } else {
        _updateRedditState();
      }
      _updateWallpaper(force: true);
    }
    if (_initialized && _bingConfig != _lastBingConfig) {
      final marketChanged = _bingConfig.$3 != _lastBingConfig.$3;
      _lastBingConfig = _bingConfig;
      _updateBingState(forceRefresh: marketChanged);
      _updateWallpaper(force: true);
    }
  }

  @override
  void dispose() {
    _settingsService.removeListener(_onSettingsChanged);
    _timer?.cancel();
    _slideshowTimer?.cancel();
    _redditTimer?.cancel();
    _redditDebounce?.cancel();
    _bingTimer?.cancel();
    super.dispose();
  }

  Future<void> _init() async {
    final directory = await getApplicationDocumentsDirectory();
    _wallpaperFile = File("${directory.path}/wallpaper");
    _wallpaperDayFile = File("${directory.path}/wallpaper_day");
    _wallpaperNightFile = File("${directory.path}/wallpaper_night");
    _wallpaperVideoFile = File("${directory.path}/wallpaper_video");
    _wallpaperDayVideoFile = File("${directory.path}/wallpaper_day_video");
    _wallpaperNightVideoFile = File("${directory.path}/wallpaper_night_video");
    _slideshow = UnsplashSlideshow(Directory("${directory.path}/slideshow"));
    _slideshowFile = newestCachedImage(_slideshow.cacheDir);
    _redditSlideshow = RedditSlideshow(Directory("${directory.path}/reddit_slideshow"));
    _redditFile = newestCachedImage(_redditSlideshow.cacheDir);
    _bing = BingWallpaper(Directory("${directory.path}/bing_wallpaper"));
    _bingFile = newestCachedImage(_bing.cacheDir);
    _initialized = true;

    _lastTimeBasedEnabled = _settingsService.timeBasedWallpaperEnabled;
    _lastSlideshowConfig = _slideshowConfig;
    _lastRedditConfig = _redditConfig;
    _lastBingConfig = _bingConfig;
    _updateWallpaper();
    _updateTimerState();
    _updateSlideshowState();
    _updateRedditState();
    _updateBingState();
  }

  void _updateBingState({bool forceRefresh = false}) {
    _bingTimer?.cancel();
    _bingTimer = null;
    if (!_settingsService.bingWallpaperEnabled) return;
    if (_settingsService.bingAutoDaily) {
      _bingTimer = Timer.periodic(bingCheckInterval, (_) => refreshBingWallpaper());
      refreshBingWallpaper(force: forceRefresh);
    } else if (_bingFile == null || !_bingFile!.existsSync()) {
      // Manual mode without a cached image (e.g. cleared storage): show the latest one.
      refreshBingWallpaper(force: true);
    }
  }

  /// Images the user can pick from, newest first. Empty when offline.
  Future<List<BingImage>> bingArchive() => _bing.archive(_settingsService.bingMarket);

  /// Shows the latest image of the day unless it is already on screen.
  Future<void> refreshBingWallpaper({bool force = false}) async {
    if (_bingBusy) return;
    _bingBusy = true;
    try {
      final images = await _bing.archive(_settingsService.bingMarket);
      if (images.isEmpty || !_settingsService.bingWallpaperEnabled) return;
      // The user pinned an image while this request was in flight.
      if (!force && !_settingsService.bingAutoDaily) return;
      final latest = images.first;
      final cached = _bingFile;
      if (!force && cached != null && cached.existsSync() && _settingsService.bingCurrentDate == latest.startDate) {
        return;
      }
      await _showBingImage(latest);
    } finally {
      _bingBusy = false;
    }
  }

  /// Pins [image] as the wallpaper: turns Bing on and auto-daily off. False when the download fails.
  Future<bool> selectBingImage(BingImage image) async {
    if (!await _showBingImage(image)) return false;
    await _settingsService.setBingAutoDaily(false);
    if (!_settingsService.bingWallpaperEnabled) {
      await _settingsService.setBingWallpaperEnabled(true);
    }
    return true;
  }

  Future<bool> _showBingImage(BingImage image) async {
    final file = await _bing.download(image);
    if (file == null) return false;
    _bingFile = file;
    await _settingsService.setBingCurrentImage(date: image.startDate, copyright: image.copyright);
    _updateWallpaper(force: true);
    return true;
  }

  void _updateSlideshowState() {
    _slideshowTimer?.cancel();
    _slideshowTimer = null;
    if (!_settingsService.unsplashSlideshowEnabled) return;
    final interval = Duration(minutes: _settingsService.unsplashIntervalMinutes);
    _slideshowTimer = Timer.periodic(interval, (_) => _advanceSlideshow());
    final file = _slideshowFile;
    // Reuse the cached image after a reboot unless it is already due for a change.
    if (isWallpaperDueForChange(file, interval)) {
      _advanceSlideshow();
    }
  }

  Future<void> _advanceSlideshow() async {
    final hour = DateTime.now().hour;
    // Same 6h-18h day/night split as the time-based wallpaper.
    final isDay = hour >= 6 && hour < 18;
    final result = await _slideshow.next(
      isDay
          ? pickSlideshowFilter(_settingsService.unsplashDaySources, defaultDaySlideshowSources, _random)
          : pickSlideshowFilter(_settingsService.unsplashNightSources, defaultNightSlideshowSources, _random),
      _settingsService.unsplashAccessKey,
    );
    if (result == null || !_settingsService.unsplashSlideshowEnabled) return;
    final (file, author) = result;
    _slideshowFile = file;
    await _settingsService.setUnsplashAuthor(author);
    _updateWallpaper(force: true);
  }

  void _updateRedditState() {
    _redditTimer?.cancel();
    _redditTimer = null;
    if (!_settingsService.redditWallpaperEnabled) return;
    final interval = Duration(minutes: _settingsService.redditIntervalMinutes);
    _redditTimer = Timer.periodic(interval, (_) => advanceRedditWallpaper());
    final file = _redditFile;
    if (isWallpaperDueForChange(file, interval)) {
      advanceRedditWallpaper();
    }
  }

  Future<void> advanceRedditWallpaper() async {
    final result = await _redditSlideshow.next(
      subreddits: _settingsService.redditSubreddits,
      sort: RedditSort.fromKey(_settingsService.redditSort),
      clientId: _settingsService.redditClientId.isNotEmpty ? _settingsService.redditClientId : null,
      clientSecret: _settingsService.redditClientSecret.isNotEmpty ? _settingsService.redditClientSecret : null,
      random: _random,
    );
    if (result == null || !_settingsService.redditWallpaperEnabled) return;
    final (file, post) = result;
    _redditFile = file;
    await _settingsService.setRedditWallpaperInfo(title: post.title, author: post.author, subreddit: post.subreddit);
    _updateWallpaper(force: true);
  }

  void _updateTimerState() {
    final enabled = _settingsService.timeBasedWallpaperEnabled;
    if (enabled && (_timer == null || !_timer!.isActive)) {
      _timer = Timer.periodic(const Duration(minutes: 1), (_) => _updateWallpaper());
    } else if (!enabled && _timer != null) {
      _timer?.cancel();
      _timer = null;
    }
  }

  File? _resolveActiveVideoFile() {
    if (!isInitialized) return null;
    if (_settingsService.bingWallpaperEnabled) return null;
    if (_settingsService.redditWallpaperEnabled) return null;
    if (_settingsService.unsplashSlideshowEnabled) return null;

    final now = DateTime.now();
    final isDay = now.hour >= 6 && now.hour < 18;
    final enabled = _settingsService.timeBasedWallpaperEnabled;

    if (enabled) {
      if (isDay && _wallpaperDayVideoFile.existsSync()) {
        return _wallpaperDayVideoFile;
      }
      if (!isDay && _wallpaperNightVideoFile.existsSync()) {
        return _wallpaperNightVideoFile;
      }
      if (_wallpaperVideoFile.existsSync()) {
        return _wallpaperVideoFile;
      }
    } else if (_wallpaperVideoFile.existsSync()) {
      return _wallpaperVideoFile;
    }
    return null;
  }

  bool get isInitialized => _initialized;

  void _updateWallpaper({bool force = false}) {
    final now = DateTime.now();
    final isDay = now.hour >= 6 && now.hour < 18;
    final enabled = _settingsService.timeBasedWallpaperEnabled;

    final videoFile = _resolveActiveVideoFile();

    ImageProvider? newWallpaper;

    final slideshowFile = _slideshowFile;
    final redditFile = _redditFile;
    final bingFile = _bingFile;
    if (_settingsService.bingWallpaperEnabled && bingFile != null && bingFile.existsSync()) {
      newWallpaper = FileImage(bingFile);
    } else if (_settingsService.redditWallpaperEnabled && redditFile != null && redditFile.existsSync()) {
      newWallpaper = FileImage(redditFile);
    } else if (_settingsService.unsplashSlideshowEnabled && slideshowFile != null && slideshowFile.existsSync()) {
      newWallpaper = FileImage(slideshowFile);
    } else if (videoFile != null) {
      newWallpaper = null;
    } else if (enabled) {
      if (isDay && _wallpaperDayFile.existsSync()) {
        newWallpaper = FileImage(_wallpaperDayFile);
      } else if (!isDay && _wallpaperNightFile.existsSync()) {
        newWallpaper = FileImage(_wallpaperNightFile);
      } else if (_wallpaperFile.existsSync()) {
        newWallpaper = FileImage(_wallpaperFile); // Fallback
      }
    } else if (_wallpaperFile.existsSync()) {
      newWallpaper = FileImage(_wallpaperFile);
    }

    final videoPath = videoFile?.path;
    if (_wallpaper != newWallpaper || videoPath != _lastVideoPath || force) {
      _lastVideoPath = videoPath;
      _wallpaper = newWallpaper;
      _wallpaperRevision++;
      notifyListeners();
    }
  }

  Future<void> pickWallpaper(File sourceFile) async {
    await _saveImage(sourceFile, _wallpaperFile);
  }

  Future<void> pickWallpaperFromUri(String sourceUri) async {
    if (sourceUri.startsWith('file://')) {
      final file = File(Uri.parse(sourceUri).toFilePath());
      if (await file.exists()) {
        await pickWallpaper(file);
        return;
      }
    }
    await _saveImageBytes(await _channel.loadContentUriImage(sourceUri), _wallpaperFile);
  }

  Future<void> pickWallpaperDay(File sourceFile) async {
    await _saveImage(sourceFile, _wallpaperDayFile);
  }

  Future<void> pickWallpaperDayFromUri(String sourceUri) async {
    if (sourceUri.startsWith('file://')) {
      final file = File(Uri.parse(sourceUri).toFilePath());
      if (await file.exists()) {
        await pickWallpaperDay(file);
        return;
      }
    }
    await _saveImageBytes(await _channel.loadContentUriImage(sourceUri), _wallpaperDayFile);
  }

  Future<void> pickWallpaperNight(File sourceFile) async {
    await _saveImage(sourceFile, _wallpaperNightFile);
  }

  Future<void> pickWallpaperNightFromUri(String sourceUri) async {
    if (sourceUri.startsWith('file://')) {
      final file = File(Uri.parse(sourceUri).toFilePath());
      if (await file.exists()) {
        await pickWallpaperNight(file);
        return;
      }
    }
    await _saveImageBytes(await _channel.loadContentUriImage(sourceUri), _wallpaperNightFile);
  }

  Future<void> pickVideoWallpaper(File sourceFile) async {
    await _saveVideo(sourceFile, _wallpaperVideoFile);
  }

  Future<void> pickVideoWallpaperDay(File sourceFile) async {
    await _saveVideo(sourceFile, _wallpaperDayVideoFile);
  }

  Future<void> pickVideoWallpaperNight(File sourceFile) async {
    await _saveVideo(sourceFile, _wallpaperNightVideoFile);
  }

  /// Copies [sourceFile] next to [targetFile] under a `.tmp` name. The current
  /// wallpaper is only touched once the whole copy succeeded (see [_commitTemp]).
  Future<File> _copyToTemp(File sourceFile, File targetFile) async {
    final tempFile = File('${targetFile.path}.tmp');
    try {
      await sourceFile.openRead().cast<List<int>>().pipe(tempFile.openWrite());
      return tempFile;
    } catch (_) {
      if (await tempFile.exists()) await tempFile.delete();
      rethrow;
    }
  }

  Future<File> _writeBytesToTemp(Uint8List bytes, File targetFile) async {
    final tempFile = File('${targetFile.path}.tmp');
    try {
      await tempFile.writeAsBytes(bytes, flush: true);
      return tempFile;
    } catch (_) {
      if (await tempFile.exists()) await tempFile.delete();
      rethrow;
    }
  }

  Future<void> _commitTemp(File tempFile, File targetFile) async {
    await tempFile.rename(targetFile.path);
  }

  Future<void> _saveImage(File sourceFile, File targetFile) async {
    final tempFile = await _copyToTemp(sourceFile, targetFile);
    if (_settingsService.redditWallpaperEnabled) {
      await _settingsService.setRedditWallpaperEnabled(false);
    }
    if (_settingsService.unsplashSlideshowEnabled) {
      await _settingsService.setUnsplashSlideshowEnabled(false);
    }
    if (_settingsService.bingWallpaperEnabled) {
      await _settingsService.setBingWallpaperEnabled(false);
    }
    await _replacePairedVideo(targetFile);
    await _commitTemp(tempFile, targetFile);

    await _refreshImageWallpaper(targetFile);
  }

  Future<void> _saveImageBytes(Uint8List imageBytes, File targetFile) async {
    if (imageBytes.isEmpty) {
      throw StateError('Unable to read the selected image');
    }

    final tempFile = await _writeBytesToTemp(imageBytes, targetFile);
    if (_settingsService.redditWallpaperEnabled) {
      await _settingsService.setRedditWallpaperEnabled(false);
    }
    if (_settingsService.unsplashSlideshowEnabled) {
      await _settingsService.setUnsplashSlideshowEnabled(false);
    }
    if (_settingsService.bingWallpaperEnabled) {
      await _settingsService.setBingWallpaperEnabled(false);
    }

    await _replacePairedVideo(targetFile);
    await _commitTemp(tempFile, targetFile);

    await _refreshImageWallpaper(targetFile);
  }

  Future<void> _replacePairedVideo(File targetFile) async {
    // Setting an image means the user no longer wants a video wallpaper, so
    // remove all video wallpaper files (including unrelated ones like the
    // general wallpaper_video when setting wallpaper_day) to prevent stale
    // video playback after switching.
    await cleanVideoWallpaperFiles();
  }

  Future<void> _refreshImageWallpaper(File targetFile) async {
    await FileImage(targetFile).evict();
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();

    _updateWallpaper(force: true);
  }

  Future<void> _saveVideo(File sourceFile, File targetVideoFile) async {
    final tempFile = await _copyToTemp(sourceFile, targetVideoFile);
    final pairedImage = _pairedImageForVideo(targetVideoFile);
    if (pairedImage != null && await pairedImage.exists()) {
      await pairedImage.delete();
    }

    if (_settingsService.redditWallpaperEnabled) {
      await _settingsService.setRedditWallpaperEnabled(false);
    }
    if (_settingsService.unsplashSlideshowEnabled) {
      await _settingsService.setUnsplashSlideshowEnabled(false);
    }
    if (_settingsService.bingWallpaperEnabled) {
      await _settingsService.setBingWallpaperEnabled(false);
    }

    await _commitTemp(tempFile, targetVideoFile);

    _updateWallpaper(force: true);
  }

  File? _pairedImageForVideo(File videoFile) {
    if (videoFile.path == _wallpaperVideoFile.path) return _wallpaperFile;
    if (videoFile.path == _wallpaperDayVideoFile.path) return _wallpaperDayFile;
    if (videoFile.path == _wallpaperNightVideoFile.path) return _wallpaperNightFile;
    return null;
  }

  Future<void> setGradient(FLauncherGradient fLauncherGradient) async {
    await cleanImageWallpaperFiles();
    await cleanVideoWallpaperFiles();

    if (_settingsService.redditWallpaperEnabled) {
      await _settingsService.setRedditWallpaperEnabled(false);
    }
    if (_settingsService.unsplashSlideshowEnabled) {
      await _settingsService.setUnsplashSlideshowEnabled(false);
    }
    if (_settingsService.bingWallpaperEnabled) {
      await _settingsService.setBingWallpaperEnabled(false);
    }

    await _settingsService.setGradientUuid(fLauncherGradient.uuid);
    // Drop the in-memory wallpaper provider so the gradient is shown instead of
    // the (now deleted) image/video file. _updateWallpaper notifies listeners.
    _updateWallpaper(force: true);
  }

  // Cleaning methods

  Future<void> cleanVideoWallpaperFiles() async {
    if (await _wallpaperVideoFile.exists()) {
      await _wallpaperVideoFile.delete();
    }

    if (await _wallpaperDayVideoFile.exists()) {
      await _wallpaperDayVideoFile.delete();
    }

    if (await _wallpaperNightVideoFile.exists()) {
      await _wallpaperNightVideoFile.delete();
    }
  }

  Future<void> cleanImageWallpaperFiles() async {
    if (await _wallpaperFile.exists()) {
      await _wallpaperFile.delete();
    }

    if (await _wallpaperDayFile.exists()) {
      await _wallpaperDayFile.delete();
    }

    if (await _wallpaperNightFile.exists()) {
      await _wallpaperNightFile.delete();
    }
  }
}
