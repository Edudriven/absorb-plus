import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'gdrive_api_service.dart';

/// Manages background scanning, enriching, and matching notifications
/// with an ongoing Android foreground service (dataSync) so that sync
/// operations continue uninterrupted when the app is minimized or the screen is turned off.
class GDriveScanNotificationService {
  static const int _notificationId = 88421;
  static const String _channelId = 'gdrive_scan_channel';
  static const String _channelName = 'Google Drive Sync';
  static const String _channelDesc =
      'Progress notifications for Google Drive library scanning and metadata matching';

  static final GDriveScanNotificationService instance =
      GDriveScanNotificationService._();
  GDriveScanNotificationService._();

  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();

  bool _initialized = false;
  bool _foregroundActive = false;
  Timer? _debounceTimer;
  EnrichmentProgress? _pendingProgress;

  static void init() {
    instance._setup();
  }

  void _setup() {
    if (_initialized) return;
    _initialized = true;

    // Listen to GDriveApiService enrichmentNotifier
    GDriveApiService.enrichmentNotifier.addListener(_onProgressChanged);
  }

  void _onProgressChanged() {
    final progress = GDriveApiService.enrichmentNotifier.value;
    _pendingProgress = progress;

    if (!progress.isActive) {
      _debounceTimer?.cancel();
      _debounceTimer = null;
      unawaited(_dismissNotification());
      return;
    }

    if (_debounceTimer != null && _debounceTimer!.isActive) return;

    _debounceTimer = Timer(const Duration(milliseconds: 400), () {
      _debounceTimer = null;
      if (_pendingProgress != null) {
        unawaited(_updateNotification(_pendingProgress!));
      }
    });
  }

  Future<void> _updateNotification(EnrichmentProgress progress) async {
    if (!progress.isActive) {
      await _dismissNotification();
      return;
    }

    try {
      final androidPlugin = _plugin.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();

      if (androidPlugin != null) {
        await androidPlugin.createNotificationChannel(
          const AndroidNotificationChannel(
            _channelId,
            _channelName,
            description: _channelDesc,
            importance: Importance.low,
            showBadge: false,
          ),
        );
      }

      String title;
      if (progress.isScanning) {
        title = 'Scanning Google Drive';
      } else if (progress.isMatching) {
        title = 'Matching Book Metadata';
      } else if (progress.isEnriching) {
        title = 'Enriching Audio Tags';
      } else {
        title = 'Google Drive Sync';
      }

      String body;
      if (progress.isScanning) {
        body = progress.done > 0
            ? 'Discovered ${progress.done} book${progress.done == 1 ? '' : 's'}...'
            : 'Scanning folders for audiobooks...';
      } else if (progress.isMatching) {
        body = progress.total > 0
            ? 'Matching with Audible: ${progress.done}/${progress.total}'
            : 'Matching book metadata...';
      } else if (progress.isEnriching) {
        body = progress.total > 0
            ? 'Reading audio tags: ${progress.done}/${progress.total}'
            : 'Enriching audio tags...';
      } else {
        body = progress.displayLabel;
      }

      final hasMax = progress.total > 0;
      final curProgress = hasMax ? progress.done.clamp(0, progress.total) : 0;

      final androidDetails = AndroidNotificationDetails(
        _channelId,
        _channelName,
        channelDescription: _channelDesc,
        importance: Importance.low,
        priority: Priority.low,
        ongoing: true,
        autoCancel: false,
        showProgress: hasMax,
        maxProgress: hasMax ? progress.total : 0,
        progress: curProgress,
        icon: 'drawable/ic_notification',
      );

      if (Platform.isAndroid && !_foregroundActive && androidPlugin != null) {
        try {
          await androidPlugin.startForegroundService(
            _notificationId,
            title,
            body,
            notificationDetails: androidDetails,
            payload: 'gdrive_sync',
          );
          _foregroundActive = true;
          debugPrint('[GDriveNotif] Foreground service started for sync');
          return;
        } catch (e) {
          debugPrint('[GDriveNotif] startForegroundService failed: $e');
        }
      }

      await _plugin.show(
        _notificationId,
        title,
        body,
        NotificationDetails(android: androidDetails),
      );
    } catch (e) {
      debugPrint('[GDriveNotif] Error updating sync notification: $e');
    }
  }

  Future<void> _dismissNotification() async {
    try {
      if (_foregroundActive) {
        final androidPlugin = _plugin.resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>();
        if (androidPlugin != null) {
          await androidPlugin.stopForegroundService();
          debugPrint('[GDriveNotif] Foreground service stopped');
        }
        _foregroundActive = false;
      }
      await _plugin.cancel(_notificationId);
    } catch (e) {
      debugPrint('[GDriveNotif] Error dismissing notification: $e');
    }
  }
}
