import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:streak/app/theme/app_tokens.dart';
import 'package:streak/core/utils/app_snackbar.dart';
import 'package:streak/core/widgets/app_text_field.dart';
import 'package:streak/core/widgets/sheet_type.dart';
import 'package:streak/services/lan_sync.dart';
import 'package:streak/services/lan_sync_protocol.dart';

String lanSyncRowSubtitle(BuildContext context) {
  final sync = LanSyncService.instance;
  if (!sync.enabled) {
    return 'Sync directly with your devices on the same Wi-Fi';
  }
  final last = sync.lastSyncAt;
  final count = sync.peers.length;
  final base = count == 0
      ? 'Listening on port ${sync.activePort ?? sync.port}'
      : '$count ${count == 1 ? 'device' : 'devices'} paired';
  if (last == null) return base;
  final locale = Localizations.localeOf(context).toString();
  return '$base · ${DateFormat.Hm(locale).format(last)}';
}

Future<void> showLanSyncSheet(BuildContext context) => showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => const _LanSyncSheet(),
    );

class _LanSyncSheet extends StatefulWidget {
  const _LanSyncSheet();

  @override
  State<_LanSyncSheet> createState() => _LanSyncSheetState();
}

class _LanSyncSheetState extends State<_LanSyncSheet> {
  final _hostController = TextEditingController();
  final _portController = TextEditingController(
    text: '${LanSyncProtocol.defaultPort}',
  );
  List<String> _ips = const [];
  bool _addingHost = false;

  @override
  void initState() {
    super.initState();
    unawaited(_refreshIps());
    if (LanSyncService.instance.enabled) {
      unawaited(LanSyncService.instance.broadcastPresence());
    }
  }

  @override
  void dispose() {
    _hostController.dispose();
    _portController.dispose();
    super.dispose();
  }

  Future<void> _refreshIps() async {
    final ips = await LanSyncService.instance.localAddresses();
    if (!mounted) return;
    setState(() => _ips = ips);
  }

  Future<void> _editCode() async {
    final sync = LanSyncService.instance;
    final controller = TextEditingController(text: sync.secret);
    final saved = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('Pairing code', style: sheetTitleStyle(dialogContext, size: 18)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Enter the same code on your laptop and phone so only your devices can sync.',
              style: sheetBodyStyle(dialogContext),
            ),
            const SizedBox(height: 12),
            AppTextField(
              hint: 'e.g. K7M9-P4X2',
              controller: controller,
              autofocus: true,
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(controller.text),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (saved == null || saved.trim().isEmpty) return;
    await sync.setSecret(saved);
  }

  Future<void> _editDeviceName() async {
    final sync = LanSyncService.instance;
    final controller = TextEditingController(text: sync.deviceName);
    final saved = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('Device name', style: sheetTitleStyle(dialogContext, size: 18)),
        content: AppTextField(
          hint: 'e.g. Pixel Phone or ThinkPad',
          controller: controller,
          autofocus: true,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(controller.text),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (saved == null) return;
    await sync.setDeviceName(saved);
  }

  Future<void> _connectManualHost() async {
    final rawHost = _hostController.text.trim();
    if (rawHost.isEmpty) return;
    String host = rawHost;
    int? parsedPort = int.tryParse(_portController.text.trim());
    if (rawHost.contains(':') && !rawHost.startsWith('[')) {
      final parts = rawHost.split(':');
      if (parts.length == 2) {
        host = parts[0].trim();
        parsedPort = int.tryParse(parts[1].trim()) ?? parsedPort;
      }
    }
    setState(() => _addingHost = true);
    final outcome = await LanSyncService.instance.syncWithHost(
      host,
      targetPort: parsedPort ?? LanSyncProtocol.defaultPort,
    );
    if (!mounted) return;
    setState(() => _addingHost = false);
    if (outcome.error == null) {
      _hostController.clear();
      AppSnackbar.success(
        context,
        outcome.brought > 0
            ? 'Synced (${outcome.brought} updates received)'
            : 'Connected & in sync',
      );
    } else {
      AppSnackbar.error(context, outcome.error!);
    }
  }

  Future<void> _syncNow() async {
    final result = await LanSyncService.instance.syncAll();
    if (!mounted) return;
    if (result.syncedPeers == 0 && result.errors.isEmpty) {
      AppSnackbar.info(
        context,
        'No devices found yet. Make sure both devices are on the same Wi-Fi with the same pairing code, or add an IP below.',
      );
      return;
    }
    if (result.errors.isNotEmpty) {
      AppSnackbar.warning(context, result.errors.first);
      return;
    }
    AppSnackbar.success(
      context,
      result.broughtChanges > 0
          ? 'Synced ${result.syncedPeers} device(s) · ${result.broughtChanges} updates'
          : 'Synced ${result.syncedPeers} device(s) · Up to date',
    );
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    return SafeArea(
      top: false,
      child: ListenableBuilder(
        listenable: LanSyncService.instance,
        builder: (context, _) {
          final sync = LanSyncService.instance;
          final port = sync.activePort ?? sync.port;
          final ipLabel = _ips.isEmpty
              ? 'Port $port'
              : _ips.map((ip) => '$ip:$port').join(' · ');

          return SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(20, 4, 20, 20 + bottomInset),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SheetTitle(
                  'LAN Sync',
                  subtitle:
                      'Sync habits, to-dos, notes & photos directly with your devices on the same network.',
                ),
                const SizedBox(height: 12),
                SwitchListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  secondary: Icon(LucideIcons.wifi, color: context.tokens.muted),
                  title: Text(
                    'Enable LAN Sync',
                    style: sheetOptionStyle(context, size: 15),
                  ),
                  subtitle: Text(
                    sync.isRunning
                        ? 'Listening on $ipLabel'
                        : 'Allows local Wi-Fi connections on port $port',
                  ),
                  value: sync.enabled,
                  onChanged: (value) async {
                    await sync.setEnabled(value);
                    await _refreshIps();
                  },
                ),
                if (sync.enabled) ...[
                  SwitchListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    secondary: Icon(
                      LucideIcons.refreshCw,
                      color: context.tokens.muted,
                    ),
                    title: Text(
                      'Sync automatically',
                      style: sheetOptionStyle(context, size: 15),
                    ),
                    subtitle: const Text(
                      'Pushes changes right away and checks peers every minute',
                    ),
                    value: sync.autoSync,
                    onChanged: sync.setAutoSync,
                  ),
                  const Divider(height: 20),
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      LucideIcons.laptop,
                      color: context.tokens.muted,
                    ),
                    title: Text(
                      'This device',
                      style: sheetOptionStyle(context, size: 15),
                    ),
                    subtitle: Text('${sync.deviceName} · $ipLabel'),
                    trailing: IconButton(
                      icon: const Icon(LucideIcons.pencil, size: 18),
                      tooltip: 'Rename device',
                      onPressed: _editDeviceName,
                    ),
                  ),
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      LucideIcons.keyRound,
                      color: context.tokens.muted,
                    ),
                    title: Text(
                      'Pairing code',
                      style: sheetOptionStyle(context, size: 15),
                    ),
                    subtitle: Text(sync.secret),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          icon: const Icon(LucideIcons.copy, size: 18),
                          tooltip: 'Copy code',
                          onPressed: () {
                            Clipboard.setData(ClipboardData(text: sync.secret));
                            AppSnackbar.success(context, 'Pairing code copied');
                          },
                        ),
                        IconButton(
                          icon: const Icon(LucideIcons.pencil, size: 18),
                          tooltip: 'Enter code from another device',
                          onPressed: _editCode,
                        ),
                      ],
                    ),
                  ),
                  if (sync.lastError != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 4, bottom: 8),
                      child: Text(
                        sync.lastError!,
                        style: sheetBodyStyle(
                          context,
                          color: context.tokens.danger,
                        ),
                      ),
                    ),
                  const Divider(height: 20),
                  Text(
                    'PAIRED DEVICES',
                    style: sheetLabelStyle(context, size: 12),
                  ),
                  const SizedBox(height: 6),
                  if (sync.peers.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: Text(
                        'No devices discovered yet. Open LAN Sync with the same pairing code on your other device, or add its IP address below.',
                        style: sheetBodyStyle(context),
                      ),
                    )
                  else
                    for (final peer in sync.peers)
                      ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(
                          LucideIcons.monitor,
                          color: context.colors.primary,
                        ),
                        title: Text(
                          peer.displayName,
                          style: sheetOptionStyle(context, size: 15),
                        ),
                        subtitle: Text(
                          peer.lastSyncAt == null
                              ? '${peer.host}:${peer.port}'
                              : '${peer.host}:${peer.port} · Synced ${DateFormat.Hm().format(peer.lastSyncAt!)}',
                        ),
                        trailing: IconButton(
                          icon: const Icon(LucideIcons.trash2, size: 18),
                          tooltip: 'Remove device',
                          onPressed: () => sync.removePeer(peer),
                        ),
                        onTap: sync.isSyncing
                            ? null
                            : () async {
                                final out = await sync.syncWithHost(
                                  peer.host,
                                  targetPort: peer.port,
                                );
                                if (!context.mounted) return;
                                out.error == null
                                    ? AppSnackbar.success(
                                        context,
                                        out.brought > 0
                                            ? 'Synced (${out.brought} updates)'
                                            : 'Up to date with ${peer.displayName}',
                                      )
                                    : AppSnackbar.error(context, out.error!);
                              },
                      ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        flex: 3,
                        child: AppTextField(
                          hint: 'Device IP (e.g. 192.168.1.42)',
                          controller: _hostController,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: AppTextField(
                          hint: 'Port',
                          controller: _portController,
                          keyboardType: TextInputType.number,
                        ),
                      ),
                      const SizedBox(width: 8),
                      IconButton.filled(
                        onPressed: _addingHost ? null : _connectManualHost,
                        icon: _addingHost
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(LucideIcons.plus, size: 20),
                        tooltip: 'Connect & sync',
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: sync.isSyncing ? null : _syncNow,
                      icon: sync.isSyncing
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(LucideIcons.refreshCw, size: 16),
                      label: Text(sync.isSyncing ? 'Syncing...' : 'Sync now'),
                    ),
                  ),
                ],
              ],
            ),
          );
        },
      ),
    );
  }
}
