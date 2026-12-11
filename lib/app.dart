import 'package:dynamic_color/dynamic_color.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lectra/core/constants/app_constants.dart';
import 'package:lectra/core/constants/route_paths.dart';
import 'package:lectra/core/routing/app_router.dart';
import 'package:lectra/core/services/update_controller.dart';
import 'package:lectra/core/theme/app_theme.dart';
import 'package:lectra/features/attendance/controller.dart';
import 'package:lectra/features/notifications/notification_scheduler.dart';
import 'package:lectra/features/notifications/notification_service.dart';
import 'package:lectra/features/settings/controller.dart';
import 'package:lectra/shared/widgets/update_dialog.dart';

/// Root widget of the Lectra application.
///
/// Wires together Material 3 theming (with dynamic color support on
/// Android 12+), go_router based navigation, the user's chosen
/// theme mode from Settings, and the once-per-day OTA update check.
class LectraApp extends ConsumerStatefulWidget {
  const LectraApp({super.key});

  @override
  ConsumerState<LectraApp> createState() => _LectraAppState();
}

class _LectraAppState extends ConsumerState<LectraApp>
    with WidgetsBindingObserver {
  bool _promptShown = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);

    // Tapping the body of a reminder opens that subject.
    NotificationService.instance.onTapSubject = _openSubject;

    // Permission is requested only once the UI is on screen: the
    // system dialog can't reliably be shown before the first frame.
    WidgetsBinding.instance.addPostFrameCallback((_) => _startReminders());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    NotificationService.instance.onTapSubject = null;
    super.dispose();
  }

  Future<void> _startReminders() async {
    final service = NotificationService.instance;

    final permissionChanged = await service.requestPermissionOnFirstRun();
    if (!mounted) return;
    if (permissionChanged) {
      ref.invalidate(notificationPermissionProvider);
      ref.invalidate(notificationSchedulerProvider);
    }

    // The app may have been launched by tapping a reminder.
    final launchSubjectId = await service.takeLaunchSubjectId();
    if (!mounted || launchSubjectId == null) return;
    _openSubject(launchSubjectId);
  }

  void _openSubject(int subjectId) {
    AppRouter.router.go('${RoutePaths.subjects}/$subjectId');
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;

    // Attendance buttons on a notification save from a separate
    // background isolate, which this isolate's providers know nothing
    // about — so re-read attendance whenever the app comes back.
    ref.invalidate(subjectAttendanceStatsProvider);
    ref.invalidate(subjectAttendanceRecordsProvider);

    // The user may have changed notification settings meanwhile.
    ref.invalidate(notificationPermissionProvider);

    // Keep the 14-day reminder window rolling forward.
    if (NotificationService.instance.isScheduleStale) {
      ref.invalidate(notificationSchedulerProvider);
    }
  }

  @override
  Widget build(BuildContext context) {
    final themeMode = ref.watch(themeModeControllerProvider);

    // Activates class reminders for the lifetime of the app.
    ref.watch(notificationSchedulerProvider);

    ref.listen(updateControllerProvider, (previous, next) {
      final info = next.valueOrNull;
      if (info != null && !_promptShown) {
        _promptShown = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          final navigatorContext =
              AppRouter.router.routerDelegate.navigatorKey.currentContext;
          if (navigatorContext != null) {
            UpdateDialog.showIfNeeded(navigatorContext, info);
          }
        });
      }
    });

    return DynamicColorBuilder(
      builder: (lightDynamic, darkDynamic) {
        return MaterialApp.router(
          title: AppConstants.appName,
          debugShowCheckedModeBanner: false,
          theme: AppTheme.light(lightDynamic),
          darkTheme: AppTheme.dark(darkDynamic),
          themeMode: themeMode,
          routerConfig: AppRouter.router,
        );
      },
    );
  }
}