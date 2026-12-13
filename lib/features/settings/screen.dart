import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lectra/core/constants/app_constants.dart';
import 'package:lectra/features/ads/banner_ad_widget.dart';
import 'package:lectra/features/notifications/notification_scheduler.dart';
import 'package:lectra/features/notifications/notification_service.dart';
import 'package:lectra/features/settings/controller.dart';

/// Application settings and preferences.
///
/// Covers appearance (theme mode), the attendance target used by
/// the Analytics section on each Subject Detail page, and basic app
/// info. Changes take effect immediately app-wide since both
/// [themeModeControllerProvider] and [attendanceTargetProvider] are
/// watched directly by the screens that use them.
class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final attendanceTarget = ref.watch(attendanceTargetProvider);

    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        children: [
          const _SectionHeader('Appearance'),
          const _ThemeModeTile(),
          const Divider(height: 1),
          const _SectionHeader('Attendance'),
          _AttendanceTargetTile(target: attendanceTarget),
          const Divider(height: 1),
          const _SectionHeader('Notifications'),
          const _ClassRemindersTile(),
          const Divider(height: 1),
          const _SectionHeader('About'),
          const ListTile(
            leading: Icon(Icons.info_outline),
            title: Text(AppConstants.appName),
            subtitle: Text('Track your classes, schedule, and attendance.'),
          ),
          const Divider(height: 1),
          const Padding(
            padding: EdgeInsets.only(top: 8, bottom: 4),
            child: AppBannerAd(),
          ),
        ],
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader(this.label);

  final String label;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelLarge?.copyWith(
              color: Theme.of(context).colorScheme.primary,
              fontWeight: FontWeight.w700,
            ),
      ),
    );
  }
}

class _ThemeModeTile extends ConsumerWidget {
  const _ThemeModeTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final themeMode = ref.watch(themeModeControllerProvider);

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Theme'),
          const SizedBox(height: 4),
          SegmentedButton<ThemeMode>(
            segments: const [
              ButtonSegment(
                value: ThemeMode.system,
                label: Text('System'),
                icon: Icon(Icons.brightness_auto_outlined),
              ),
              ButtonSegment(
                value: ThemeMode.light,
                label: Text('Light'),
                icon: Icon(Icons.light_mode_outlined),
              ),
              ButtonSegment(
                value: ThemeMode.dark,
                label: Text('Dark'),
                icon: Icon(Icons.dark_mode_outlined),
              ),
            ],
            selected: {themeMode},
            onSelectionChanged: (selection) {
              ref
                  .read(themeModeControllerProvider.notifier)
                  .setThemeMode(selection.first);
            },
          ),
          const SizedBox(height: 12),
        ],
      ),
    );
  }
}

class _AttendanceTargetTile extends ConsumerWidget {
  const _AttendanceTargetTile({required this.target});

  final double target;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text('Attendance target'),
              Text(
                '${target.round()}%',
                style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: Theme.of(context).colorScheme.primary,
                    ),
              ),
            ],
          ),
          Slider(
            value: target,
            min: 50,
            max: 100,
            divisions: 50,
            label: '${target.round()}%',
            onChanged: (value) {
              ref
                  .read(attendanceTargetProvider.notifier)
                  .setAttendanceTarget(value);
            },
          ),
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              'Used by each subject\'s Analytics section to show how '
              'many classes you can miss or need to attend to stay '
              'above this percentage.',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Shows whether class reminders can be delivered and lets the user
/// fix it: re-request permission, open system settings, or send a
/// test notification to try the attendance buttons.
class _ClassRemindersTile extends ConsumerWidget {
  const _ClassRemindersTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final permission = ref.watch(notificationPermissionProvider);

    return permission.when(
      loading: () => const ListTile(
        leading: Icon(Icons.notifications_outlined),
        title: Text('Class reminders'),
        subtitle: Text('Checking…'),
      ),
      error: (_, __) => const ListTile(
        leading: Icon(Icons.notifications_off_outlined),
        title: Text('Class reminders'),
        subtitle: Text("Couldn't check notification status."),
      ),
      data: (state) {
        if (!state.notificationsEnabled) {
          return ListTile(
            leading: const Icon(Icons.notifications_off_outlined),
            title: const Text('Class reminders are off'),
            subtitle: const Text(
              'Allow notifications to get a reminder 5 minutes before '
              'each class and an attendance prompt 5 minutes after it ends.',
            ),
            trailing: FilledButton.tonal(
              onPressed: () async {
                await NotificationService.instance.enableNotifications();
                ref.invalidate(notificationPermissionProvider);
                ref.invalidate(notificationSchedulerProvider);
              },
              child: const Text('Enable'),
            ),
          );
        }

        return Column(
          children: [
            ListTile(
              leading: const Icon(Icons.notifications_active_outlined),
              title: const Text('Class reminders are on'),
              subtitle: Text(
                state.exactAlarmsAllowed
                    ? '5 minutes before each class, and 5 minutes after it '
                        'ends with Present / Absent / Cancelled buttons.'
                    : 'Reminders may arrive a few minutes late. Allow '
                        '"Alarms & reminders" for on-time delivery.',
              ),
              trailing: state.exactAlarmsAllowed
                  ? null
                  : TextButton(
                      onPressed: () async {
                        await NotificationService.instance
                            .requestExactAlarmPermission();
                        ref.invalidate(notificationPermissionProvider);
                        ref.invalidate(notificationSchedulerProvider);
                      },
                      child: const Text('Allow'),
                    ),
            ),
            ListTile(
              leading: const Icon(Icons.send_outlined),
              title: const Text('Send test reminder'),
              subtitle: const Text(
                'Try the attendance buttons now. Nothing is recorded.',
              ),
              onTap: () => NotificationService.instance.showTestReminder(),
            ),
          ],
        );
      },
    );
  }
}
