import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:extended_text/extended_text.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_breadcrumb/flutter_breadcrumb.dart';
import 'package:flutter_hbb/common/widgets/dialog.dart';
import 'package:flutter_hbb/desktop/widgets/list_search_action_listener.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/models/file_model.dart';
import 'package:flutter_hbb/web/dummy.dart'
    if (dart.library.html) 'package:flutter_hbb/web/web_unique.dart';
import 'package:get/get.dart';

import '../../common.dart';
import '../../consts.dart';
import '../../desktop/widgets/material_mod_popup_menu.dart' as mod_menu;
import '../../models/model.dart';
import '../../models/platform_model.dart';
import '../widgets/popup_menu.dart';

/// status of location bar
enum LocationStatus {
  /// normal bread crumb bar
  bread,

  /// show path text field
  pathLocation,

  /// show file search bar text field
  fileSearchBar
}

/// The status of currently focused scope of the mouse
enum MouseFocusScope {
  /// Mouse is in local field.
  local,

  /// Mouse is in remote field.
  remote,

  /// Mouse is not in local field, remote neither.
  none
}

const double _kFtRowHeight = 34.0;
const double _kFtHeaderHeight = 32.0;
const double _kFtCheckboxColWidth = 36.0;
const double _kFtModifiedColWidth = 130.0;
const double _kFtTypeColWidth = 74.0;
const double _kFtSizeColWidth = 78.0;

class _FtColors {
  static const Color accent = Color(0xFF2B7DE9);
  static const Color accentHover = Color(0xFF1D6AD6);
  static const Color success = Color(0xFF16A34A);
  static const Color warning = Color(0xFFD97706);
  static const Color danger = Color(0xFFDC2626);
  static const Color folderAmber = Color(0xFFF59E0B);

  static bool isDark(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark;

  static Color pageBg(BuildContext context) =>
      isDark(context) ? const Color(0xFF11161F) : const Color(0xFFF5F7FA);

  static Color cardBg(BuildContext context) =>
      isDark(context) ? const Color(0xFF18202C) : Colors.white;

  static Color toolbarBg(BuildContext context) =>
      isDark(context) ? const Color(0xFF1B2432) : const Color(0xFFFAFBFD);

  static Color tableHeaderBg(BuildContext context) =>
      isDark(context) ? const Color(0xFF1F2937) : const Color(0xFFF4F6F9);

  static Color border(BuildContext context) =>
      isDark(context) ? const Color(0xFF2B3648) : const Color(0xFFE2E8F0);

  static Color textPrimary(BuildContext context) =>
      isDark(context) ? const Color(0xFFF1F5F9) : const Color(0xFF0F172A);

  static Color textSecondary(BuildContext context) =>
      isDark(context) ? const Color(0xFF94A3B8) : const Color(0xFF64748B);

  static Color textMuted(BuildContext context) =>
      isDark(context) ? const Color(0xFF64748B) : const Color(0xFF94A3B8);

  static Color hoverBg(BuildContext context) =>
      isDark(context) ? const Color(0x14FFFFFF) : const Color(0x0A0F172A);

  static Color selectedBg(BuildContext context) =>
      isDark(context) ? const Color(0x2E3B82F6) : const Color(0x1A2B7DE9);

  static Color disabledBtnBg(BuildContext context) =>
      isDark(context) ? const Color(0xFF263142) : const Color(0xFFE2E8F0);

  static Color disabledBtnFg(BuildContext context) =>
      isDark(context) ? const Color(0xFF64748B) : const Color(0xFF94A3B8);

  static Color localBadgeBg(BuildContext context) =>
      isDark(context) ? const Color(0xFF283548) : const Color(0xFFE2E8F0);

  static Color localBadgeFg(BuildContext context) =>
      isDark(context) ? const Color(0xFFCBD5E1) : const Color(0xFF475569);

  static Color remoteBadgeBg(BuildContext context) =>
      isDark(context) ? const Color(0xFF14532D) : const Color(0xFFDCFCE7);

  static Color remoteBadgeFg(BuildContext context) =>
      isDark(context) ? const Color(0xFF86EFAC) : const Color(0xFF15803D);
}

String _formatEntryTime(DateTime dt) {
  final y = dt.year.toString().padLeft(4, '0');
  final m = dt.month.toString().padLeft(2, '0');
  final d = dt.day.toString().padLeft(2, '0');
  final h = dt.hour.toString().padLeft(2, '0');
  final min = dt.minute.toString().padLeft(2, '0');
  return '$y/$m/$d $h:$min';
}

String _entryTypeLabel(Entry entry) {
  if (entry.isDrive) return translate('Drive');
  if (entry.isDirectory) return translate('Folder');
  final dot = entry.name.lastIndexOf('.');
  if (dot > 0 && dot < entry.name.length - 1) {
    final ext = entry.name.substring(dot + 1).toUpperCase();
    if (ext.length <= 6) {
      return ext;
    }
  }
  return translate('File');
}

String _entryDisplayName(Entry entry) {
  if (entry.displayLabel != null && entry.displayLabel!.isNotEmpty) {
    return entry.displayLabel!;
  }
  if (entry.isDrive) {
    return '(${entry.name})';
  }
  return entry.name;
}

class FileManagerPage extends StatefulWidget {
  FileManagerPage(
      {Key? key,
      required this.id,
      required this.password,
      this.loginMethod = '',
      required this.isSharedPassword,
      this.tabController,
      this.connToken,
      this.forceRelay})
      : super(key: key);
  final String id;
  final String? password;
  final String loginMethod;
  final bool? isSharedPassword;
  final bool? forceRelay;
  final String? connToken;
  final DesktopTabController? tabController;
  final SimpleWrapper<State<FileManagerPage>?> _lastState = SimpleWrapper(null);

  FFI get ffi => (_lastState.value! as _FileManagerPageState)._ffi;

  @override
  State<StatefulWidget> createState() {
    final state = _FileManagerPageState();
    _lastState.value = state;
    return state;
  }
}

class _FileManagerPageState extends State<FileManagerPage>
    with AutomaticKeepAliveClientMixin, WidgetsBindingObserver {
  final _mouseFocusScope = Rx<MouseFocusScope>(MouseFocusScope.none);
  final _overlayKeyState = OverlayKeyState();
  final _uniqueKey = UniqueKey();
  final _transferPanelHeight = 185.0.obs;
  final _transferPanelCollapsed = false.obs;
  final _transferScrollController = ScrollController();

  late FFI _ffi;

  FileModel get model => _ffi.fileModel;
  JobController get jobController => model.jobController;

  @override
  void initState() {
    super.initState();
    _ffi = FFI(null);
    _ffi.start(widget.id,
        isFileTransfer: true,
        password: widget.password,
        loginMethod: widget.loginMethod,
        isSharedPassword: widget.isSharedPassword,
        connToken: widget.connToken,
        forceRelay: widget.forceRelay);
    if (!isWeb) {
      unawaited(model.localController.preloadLocal());
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _ffi.dialogManager
          .showLoading(translate('Connecting...'), onCancel: closeConnection);
    });
    Get.put<FFI>(_ffi, tag: 'ft_${widget.id}');
    WakelockManager.enable(_uniqueKey);
    if (isWeb) {
      _ffi.ffiModel.updateEventListener(_ffi.sessionId, widget.id);
    }
    debugPrint("File manager page init success with id ${widget.id}");
    _ffi.dialogManager.setOverlayState(_overlayKeyState);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.tabController?.onSelected?.call(widget.id);
    });
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    _transferScrollController.dispose();
    model.close().whenComplete(() {
      _ffi.close();
      _ffi.dialogManager.dismissAll();
      WakelockManager.disable(_uniqueKey);
      Get.delete<FFI>(tag: 'ft_${widget.id}');
    });
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  bool get wantKeepAlive => true;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state == AppLifecycleState.resumed) {
      jobController.jobTable.refresh();
    }
  }

  Widget willPopScope(Widget child) {
    if (isWeb) {
      return PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) {
            clientClose(_ffi.sessionId, _ffi);
          }
        },
        child: child,
      );
    } else {
      return child;
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return Overlay(key: _overlayKeyState.key, initialEntries: [
      OverlayEntry(builder: (_) {
        return willPopScope(Scaffold(
          backgroundColor: _FtColors.pageBg(context),
          body: Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
            child: Column(
              children: [
                Expanded(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (!isWeb) ...[
                        Expanded(
                          child: dropArea(FileManagerView(
                              model.localController, _ffi, _mouseFocusScope)),
                        ),
                        const SizedBox(width: 12),
                      ],
                      Expanded(
                        child: dropArea(FileManagerView(
                            model.remoteController, _ffi, _mouseFocusScope)),
                      ),
                    ],
                  ),
                ),
                _buildTransferResizeHandle(context),
                _buildTransferListPanel(context),
              ],
            ),
          ),
        ));
      })
    ]);
  }

  Widget _buildTransferResizeHandle(BuildContext context) {
    return Obx(() {
      if (_transferPanelCollapsed.isTrue) {
        return const SizedBox(height: 8);
      }
      return MouseRegion(
        cursor: SystemMouseCursors.resizeRow,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onVerticalDragUpdate: (details) {
            final next = (_transferPanelHeight.value - details.delta.dy)
                .clamp(115.0, 360.0);
            _transferPanelHeight.value = next;
          },
          child: SizedBox(
            height: 10,
            child: Center(
              child: Container(
                width: 36,
                height: 3,
                decoration: BoxDecoration(
                  color: _FtColors.border(context),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
          ),
        ),
      );
    });
  }

  Widget _buildTransferListPanel(BuildContext context) {
    return Obx(() {
      final collapsed = _transferPanelCollapsed.isTrue;
      final jobs = jobController.jobTable;
      final activeCount = jobs
          .where((j) =>
              j.state == JobState.inProgress ||
              j.state == JobState.none ||
              j.state == JobState.paused)
          .length;
      final hasRunning = jobController.hasRunningJobs;
      final hasPaused = jobController.hasPausedJobs;
      final hasActive = jobController.hasActiveJobs;
      final hasFinished = jobController.hasFinishedJobs;

      return Container(
        height: collapsed ? 40.0 : _transferPanelHeight.value,
        decoration: BoxDecoration(
          color: _FtColors.cardBg(context),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: _FtColors.border(context), width: 1),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(7),
          child: Column(
            children: [
              // Panel header bar
              Container(
                height: 38,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                decoration: BoxDecoration(
                  color: _FtColors.toolbarBg(context),
                  border: collapsed
                      ? null
                      : Border(
                          bottom: BorderSide(
                            color: _FtColors.border(context),
                            width: 1,
                          ),
                        ),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.swap_horiz_rounded,
                      size: 16,
                      color: _FtColors.accent,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      translate('Transfer list'),
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: _FtColors.textPrimary(context),
                      ),
                    ),
                    if (jobs.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 7, vertical: 1.5),
                        decoration: BoxDecoration(
                          color: activeCount > 0
                              ? _FtColors.accent.withOpacity(0.14)
                              : _FtColors.localBadgeBg(context),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          activeCount > 0
                              ? '$activeCount / ${jobs.length}'
                              : '${jobs.length}',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: activeCount > 0
                                ? _FtColors.accent
                                : _FtColors.textSecondary(context),
                          ),
                        ),
                      ),
                    ],
                    const Spacer(),
                    if (!isWeb) ...[
                      _TransferHeaderAction(
                        icon: Icons.pause_rounded,
                        label: translate('Pause all'),
                        enabled: hasRunning,
                        onTap: () => jobController.pauseAllJobs(),
                      ),
                      const SizedBox(width: 6),
                    ],
                    _TransferHeaderAction(
                      icon: Icons.play_arrow_rounded,
                      label: translate('Start all'),
                      enabled: hasPaused,
                      onTap: () => jobController.resumeAllPausedJobs(),
                    ),
                    const SizedBox(width: 6),
                    _TransferHeaderAction(
                      icon: Icons.close_rounded,
                      label: translate('Cancel all'),
                      enabled: hasActive,
                      onTap: () => jobController.cancelAllActiveJobs(),
                    ),
                    const SizedBox(width: 6),
                    _TransferHeaderAction(
                      icon: Icons.delete_sweep_outlined,
                      label: translate('Clear finished'),
                      enabled: hasFinished,
                      onTap: () => jobController.clearFinishedJobs(),
                    ),
                    const SizedBox(width: 4),
                    _CompactIconBtn(
                      icon: collapsed
                          ? Icons.keyboard_arrow_up_rounded
                          : Icons.keyboard_arrow_down_rounded,
                      tooltip: collapsed ? translate('Show') : translate('Hide'),
                      onPressed: () =>
                          _transferPanelCollapsed.value = !collapsed,
                    ),
                  ],
                ),
              ),
              if (!collapsed) ...[
                // Column headers
                Container(
                  height: 28,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  decoration: BoxDecoration(
                    color: _FtColors.tableHeaderBg(context),
                    border: Border(
                      bottom: BorderSide(
                          color: _FtColors.border(context), width: 1),
                    ),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        flex: 3,
                        child: _transferHeaderText(context, translate('Name')),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        flex: 3,
                        child:
                            _transferHeaderText(context, translate('Status')),
                      ),
                      const SizedBox(width: 8),
                      SizedBox(
                        width: 82,
                        child: _transferHeaderText(context, translate('Size')),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        flex: 3,
                        child: _transferHeaderText(
                            context, translate('Source path')),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        flex: 3,
                        child: _transferHeaderText(
                            context, translate('Target path')),
                      ),
                      const SizedBox(width: 8),
                      SizedBox(
                        width: 84,
                        child: Center(
                          child: _transferHeaderText(
                              context, translate('Actions')),
                        ),
                      ),
                    ],
                  ),
                ),
                // Transfer rows or empty state
                Expanded(
                  child: jobs.isEmpty
                      ? Center(
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.inbox_outlined,
                                size: 18,
                                color: _FtColors.textMuted(context),
                              ),
                              const SizedBox(width: 6),
                              Text(
                                translate('No transfer tasks'),
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: _FtColors.textMuted(context),
                                ),
                              ),
                            ],
                          ),
                        )
                      : ListView.separated(
                          controller: _transferScrollController,
                          itemCount: jobs.length,
                          separatorBuilder: (_, __) => Divider(
                            height: 1,
                            thickness: 1,
                            color: _FtColors.border(context).withOpacity(0.55),
                          ),
                          itemBuilder: (context, index) =>
                              _buildTransferRow(context, jobs[index], index),
                        ),
                ),
              ],
            ],
          ),
        ),
      );
    });
  }

  Widget _transferHeaderText(BuildContext context, String label) {
    return Text(
      label,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: 11.5,
        fontWeight: FontWeight.w500,
        color: _FtColors.textSecondary(context),
      ),
    );
  }

  Widget _buildTransferRow(BuildContext context, JobProgress job, int index) {
    final name = job.fileName.isNotEmpty ? job.fileName : job.jobName;
    final sizeText = job.totalSize > 0
        ? readableFileSize(job.totalSize.toDouble())
        : '--';
    final targetPath = job.to.isNotEmpty ? job.to : '--';

    Widget directionIcon() {
      switch (job.type) {
        case JobType.deleteDir:
        case JobType.deleteFile:
          return const Icon(Icons.delete_outline_rounded,
              size: 15, color: _FtColors.danger);
        default:
          return Icon(
            job.isRemoteToLocal
                ? Icons.south_west_rounded
                : Icons.north_east_rounded,
            size: 15,
            color: job.isRemoteToLocal ? _FtColors.success : _FtColors.accent,
          );
      }
    }

    Widget statusWidget() {
      if (job.type == JobType.transfer && job.state == JobState.inProgress) {
        final pct = job.percent.clamp(0.0, 1.0);
        final speedText =
            job.recvJobRes ? ' · ${readableFileSize(job.speed)}/s' : '';
        return Row(
          children: [
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(999),
                child: LinearProgressIndicator(
                  value: pct,
                  minHeight: 6,
                  backgroundColor: _FtColors.border(context),
                  valueColor: const AlwaysStoppedAnimation(_FtColors.accent),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '${job.percentText}$speedText',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
                color: _FtColors.textSecondary(context),
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        );
      }

      if (job.type == JobType.transfer && job.state == JobState.paused) {
        final pct = job.percent.clamp(0.0, 1.0);
        return Row(
          children: [
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(999),
                child: LinearProgressIndicator(
                  value: pct,
                  minHeight: 6,
                  backgroundColor: _FtColors.border(context),
                  valueColor: const AlwaysStoppedAnimation(_FtColors.warning),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '${translate('Paused')} · ${job.percentText}',
              style: const TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
                color: _FtColors.warning,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
          ],
        );
      }

      Color dotColor;
      String label;
      if (job.state == JobState.done) {
        if (job.err == 'cancel') {
          dotColor = _FtColors.textMuted(context);
          label = translate('Cancel');
        } else if (job.err == 'skipped') {
          dotColor = _FtColors.warning;
          label = translate('Skipped');
        } else {
          dotColor = _FtColors.success;
          label = translate('Finished');
        }
      } else if (job.state == JobState.error) {
        dotColor = _FtColors.danger;
        label = job.err.isNotEmpty
            ? '${translate('Error')}: ${job.err}'
            : translate('Error');
      } else if (job.state == JobState.paused) {
        dotColor = _FtColors.warning;
        label = translate('Paused');
      } else {
        dotColor = _FtColors.textMuted(context);
        label = job.getStatus().isNotEmpty
            ? job.getStatus()
            : translate('Waiting');
      }

      return Tooltip(
        message: label,
        waitDuration: const Duration(milliseconds: 400),
        child: Row(
          children: [
            Container(
              width: 6.5,
              height: 6.5,
              decoration: BoxDecoration(
                color: dotColor,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  color: job.state == JobState.error
                      ? _FtColors.danger
                      : _FtColors.textSecondary(context),
                ),
              ),
            ),
          ],
        ),
      );
    }

    return Container(
      height: 36,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Row(
        children: [
          Expanded(
            flex: 3,
            child: Tooltip(
              message: name,
              waitDuration: const Duration(milliseconds: 400),
              child: Row(
                children: [
                  directionIcon(),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: _FtColors.textPrimary(context),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(flex: 3, child: statusWidget()),
          const SizedBox(width: 8),
          SizedBox(
            width: 82,
            child: Text(
              sizeText,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                color: _FtColors.textSecondary(context),
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            flex: 3,
            child: Tooltip(
              message: job.jobName,
              waitDuration: const Duration(milliseconds: 400),
              child: ExtendedText(
                job.jobName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                overflowWidget: TextOverflowWidget(
                  position: TextOverflowPosition.start,
                  child: Text(
                    '...',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: _FtColors.textSecondary(context),
                    ),
                  ),
                ),
                style: TextStyle(
                  fontSize: 11.5,
                  color: _FtColors.textSecondary(context),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            flex: 3,
            child: Tooltip(
              message: targetPath,
              waitDuration: const Duration(milliseconds: 400),
              child: Text(
                targetPath,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  color: _FtColors.textSecondary(context),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(
            width: 84,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (job.type == JobType.transfer &&
                    job.state == JobState.inProgress &&
                    !isWeb)
                  _CompactIconBtn(
                    icon: Icons.pause_rounded,
                    tooltip: translate('Pause'),
                    size: 24,
                    iconSize: 16,
                    onPressed: () => jobController.pauseJob(job.id),
                  ),
                if (job.type == JobType.transfer &&
                    job.state == JobState.paused)
                  _CompactIconBtn(
                    icon: Icons.play_arrow_rounded,
                    tooltip: translate('Resume'),
                    size: 24,
                    iconSize: 16,
                    color: _FtColors.accent,
                    onPressed: () => jobController.resumeJob(job.id),
                  ),
                if (job.type == JobType.transfer &&
                    job.state == JobState.done &&
                    job.err.isEmpty &&
                    job.isRemoteToLocal &&
                    job.to.isNotEmpty &&
                    !isWeb)
                  _CompactIconBtn(
                    icon: Icons.folder_open_rounded,
                    tooltip: translate('Open folder'),
                    size: 24,
                    iconSize: 15,
                    onPressed: () => _openLocalTransferTarget(job),
                  ),
                _CompactIconBtn(
                  icon: (job.state == JobState.inProgress ||
                          job.state == JobState.none ||
                          job.state == JobState.paused)
                      ? Icons.close_rounded
                      : Icons.delete_outline_rounded,
                  tooltip: (job.state == JobState.inProgress ||
                          job.state == JobState.none ||
                          job.state == JobState.paused)
                      ? translate('Cancel')
                      : translate('Delete'),
                  size: 24,
                  iconSize: 15,
                  onPressed: () {
                    jobController.jobTable.removeAt(index);
                    jobController.cancelJob(job.id);
                  },
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _openLocalTransferTarget(JobProgress job) async {
    if (isWeb || !job.isRemoteToLocal) return;
    final target = job.to.trim();
    if (target.isEmpty) return;
    try {
      final fileExists = File(target).existsSync();
      final dirExists = Directory(target).existsSync();
      final parentDir = PathUtil.dirname(target, isWindows);
      if (isWindows) {
        if (fileExists) {
          final winPath = target.replaceAll('/', '\\');
          await Process.run('explorer.exe', ['/select,$winPath']);
        } else if (dirExists) {
          final winPath = target.replaceAll('/', '\\');
          await Process.run('explorer.exe', [winPath]);
        } else if (parentDir.isNotEmpty && Directory(parentDir).existsSync()) {
          final winParent = parentDir.replaceAll('/', '\\');
          await Process.run('explorer.exe', [winParent]);
        }
      } else if (isMacOS) {
        if (fileExists || dirExists) {
          await Process.run('open', ['-R', target]);
        } else if (parentDir.isNotEmpty && Directory(parentDir).existsSync()) {
          await Process.run('open', [parentDir]);
        }
      } else if (isLinux) {
        final dirToOpen = dirExists ? target : parentDir;
        if (dirToOpen.isNotEmpty && Directory(dirToOpen).existsSync()) {
          await Process.run('xdg-open', [dirToOpen]);
        }
      }
    } catch (e) {
      debugPrint('Failed to open local transfer folder $target: $e');
    }
  }

  Widget dropArea(FileManagerView fileView) {
    return DropTarget(
      onDragDone: (detail) =>
          handleDragDone(detail, fileView.controller.isLocal),
      child: fileView,
    );
  }

  void handleDragDone(DropDoneDetails details, bool isLocal) {
    if (isLocal) {
      return;
    }
    final otherSideData = model.remoteController.directoryData();
    if (otherSideData.options.isWindows &&
        (otherSideData.directory.path == '/' ||
            otherSideData.directory.path.isEmpty)) {
      showToast(translate('Please open a folder on the target side first'));
      return;
    }
    final items = SelectedItems(isLocal: true);
    for (var file in details.files) {
      final f = File(file.path);
      final isDir = FileSystemEntity.isDirectorySync(f.path);
      items.add(Entry()
        ..entryType = isDir ? 1 : 4
        ..path = file.path
        ..name = file.name
        ..size = isDir ? 0 : f.lengthSync());
    }
    model.localController.sendFiles(items, otherSideData);
  }
}

class FileManagerView extends StatefulWidget {
  final FileController controller;
  final FFI _ffi;
  final Rx<MouseFocusScope> _mouseFocusScope;

  FileManagerView(this.controller, this._ffi, this._mouseFocusScope);

  @override
  State<StatefulWidget> createState() => _FileManagerViewState();
}

class _FileManagerViewState extends State<FileManagerView> {
  final _locationStatus = LocationStatus.bread.obs;
  final _locationNode = FocusNode();
  final _locationBarKey = GlobalKey();
  final _searchText = "".obs;
  final _breadCrumbScroller = ScrollController();
  final _keyboardNode = FocusNode();
  final _listSearchBuffer = TimeoutStringBuffer();
  final _fileListScrollController = ScrollController();
  final Rx<Entry?> _rightClickEntry = Rx<Entry?>(null);

  /// [_lastClickTime], [_lastClickEntry] help to handle double click
  var _lastClickTime =
      DateTime.now().millisecondsSinceEpoch - bind.getDoubleClickTime() - 1000;
  Entry? _lastClickEntry;

  FileController get controller => widget.controller;
  bool get isLocal => widget.controller.isLocal;
  FFI get _ffi => widget._ffi;
  SelectedItems get selectedItems => controller.selectedItems;

  bool get _isWindowsThisPc =>
      controller.options.value.isWindows &&
      controller.directory.value.path == '/';

  @override
  void initState() {
    super.initState();
    _locationNode.addListener(onLocationFocusChanged);
    controller.directory.listen((_) => breadCrumbScrollToEnd());
  }

  @override
  void dispose() {
    _locationNode.removeListener(onLocationFocusChanged);
    _locationNode.dispose();
    _keyboardNode.dispose();
    _breadCrumbScroller.dispose();
    _fileListScrollController.dispose();
    super.dispose();
  }

  void onLocationFocusChanged() {
    if (!_locationNode.hasFocus &&
        _locationStatus.value != LocationStatus.fileSearchBar) {
      _locationStatus.value = LocationStatus.bread;
    }
  }

  String _deviceName() {
    if (isLocal) {
      if (!isWeb) {
        try {
          final host = Platform.localHostname.trim();
          if (host.isNotEmpty) return host;
        } catch (_) {}
      }
      return translate('Local Computer');
    }
    final pi = _ffi.ffiModel.pi;
    if (pi.isSet.isTrue && pi.hostname.trim().isNotEmpty) {
      return pi.hostname.trim();
    }
    return _ffi.id;
  }

  List<Entry> _quickAccessEntries({bool requireThisPc = true}) {
    if (requireThisPc && !_isWindowsThisPc) return const [];
    final home = controller.homePath.trim();
    if (home.isEmpty) return const [];
    const specs = [
      ('Documents', 'Documents'),
      ('Desktop', 'Desktop'),
      ('Pictures', 'Pictures'),
      ('Videos', 'Videos'),
      ('Music', 'Music'),
      ('Downloads', 'Downloads'),
    ];
    final entries = <Entry>[];
    for (final (folderName, labelKey) in specs) {
      final entryPath = PathUtil.join(home, folderName, true);
      if (isLocal && !isWeb && !Directory(entryPath).existsSync()) {
        continue;
      }
      entries.add(Entry()
        ..entryType = 1
        ..name = folderName
        ..displayLabel = translate(labelKey)
        ..path = entryPath
        ..isQuickAccess = true);
    }
    return entries;
  }

  List<Entry> _visibleEntries() {
    final raw = controller.directory.value.entries;
    final showHidden = controller.options.value.showHidden;
    final base = showHidden
        ? List<Entry>.of(raw)
        : raw.where((e) => !e.name.startsWith('.')).toList();
    if (_isWindowsThisPc) {
      base.addAll(_quickAccessEntries());
    }
    final q = _searchText.value.trim().toLowerCase();
    if (q.isEmpty) return base;
    return base.where((e) {
      final label = _entryDisplayName(e).toLowerCase();
      return label.contains(q) || e.name.toLowerCase().contains(q);
    }).toList(growable: false);
  }

  void _openEntry(Entry entry) {
    final targetPath = entry.isDrive &&
            controller.options.value.isWindows &&
            !entry.name.endsWith('\\')
        ? '${entry.name}\\'
        : entry.path;
    controller.openDirectory(targetPath);
    selectedItems.clear();
  }

  void _triggerSend(SelectedItems items) {
    if (!SelectedItems.valid(items.items)) return;
    final otherSideData = controller.getOtherSideDirectoryData();
    if (!isWeb &&
        otherSideData.options.isWindows &&
        (otherSideData.directory.path == '/' ||
            otherSideData.directory.path.isEmpty)) {
      showToast(translate('Please open a folder on the target side first'));
      return;
    }
    controller.sendFiles(items, otherSideData);
    selectedItems.clear();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildPaneHeader(context),
        const SizedBox(height: 8),
        Expanded(
          child: Container(
            decoration: BoxDecoration(
              color: _FtColors.cardBg(context),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: _FtColors.border(context), width: 1),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(7),
              child: Column(
                children: [
                  _buildToolbarRow(context),
                  Expanded(
                    child: MouseRegion(
                      onEnter: (_) {
                        widget._mouseFocusScope.value = isLocal
                            ? MouseFocusScope.local
                            : MouseFocusScope.remote;
                        _keyboardNode.requestFocus();
                      },
                      onExit: (_) =>
                          widget._mouseFocusScope.value = MouseFocusScope.none,
                      child: Focus(
                        canRequestFocus: false,
                        skipTraversal: true,
                        onKeyEvent: _onFileListKeyEvent,
                        child: _buildFileList(context),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildPaneHeader(BuildContext context) {
    final badge = Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: isLocal
            ? _FtColors.localBadgeBg(context)
            : _FtColors.remoteBadgeBg(context),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        translate(isLocal ? 'Local device' : 'Remote device'),
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: isLocal
              ? _FtColors.localBadgeFg(context)
              : _FtColors.remoteBadgeFg(context),
        ),
      ),
    );

    Widget buildDeviceTitleText(String name) => Tooltip(
          message: name,
          waitDuration: const Duration(milliseconds: 400),
          child: Text(
            name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w700,
              color: _FtColors.textPrimary(context),
              letterSpacing: -0.2,
            ),
          ),
        );

    // Keep Flexible as a direct child of Row, and only wrap remote title in Obx
    // because local hostname is a plain String (using Obx without reading an Rx
    // throws a GetX error in release mode and renders a grey ErrorWidget).
    final deviceTitle = Flexible(
      child: isLocal
          ? buildDeviceTitleText(_deviceName())
          : Obx(() => buildDeviceTitleText(_deviceName())),
    );

    final sendBtn = _buildSendActionButton(context);

    return SizedBox(
      height: 34,
      child: Row(
        children: isLocal
            ? [
                deviceTitle,
                const SizedBox(width: 8),
                badge,
                const Spacer(),
                sendBtn,
              ]
            : [
                sendBtn,
                if (isWeb) ...[
                  const SizedBox(width: 8),
                  _buildWebUploadButton(context),
                ],
                const Spacer(),
                badge,
                const SizedBox(width: 8),
                deviceTitle,
              ],
      ),
    );
  }

  Widget _buildSendActionButton(BuildContext context) {
    return Obx(() {
      final valid = SelectedItems.valid(selectedItems.items);
      final count = selectedItems.items.where((e) => !e.isDrive).length;
      final baseLabel = translate(isWeb && !isLocal ? 'Download' : 'Send');
      final label = count > 1 ? '$baseLabel ($count)' : baseLabel;

      final bg = valid ? _FtColors.accent : _FtColors.disabledBtnBg(context);
      final fg = valid ? Colors.white : _FtColors.disabledBtnFg(context);

      return SizedBox(
        height: 30,
        child: ElevatedButton(
          onPressed: valid ? () => _triggerSend(selectedItems) : null,
          style: ButtonStyle(
            elevation: const WidgetStatePropertyAll(0),
            backgroundColor: WidgetStateProperty.resolveWith((states) {
              if (!valid) return _FtColors.disabledBtnBg(context);
              if (states.contains(WidgetState.hovered)) {
                return _FtColors.accentHover;
              }
              return bg;
            }),
            foregroundColor: WidgetStatePropertyAll(fg),
            padding: const WidgetStatePropertyAll(
                EdgeInsets.symmetric(horizontal: 12)),
            shape: WidgetStatePropertyAll(RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(6),
            )),
            minimumSize: const WidgetStatePropertyAll(Size(76, 30)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: isLocal
                ? [
                    Text(
                      label,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: fg,
                      ),
                    ),
                    const SizedBox(width: 5),
                    Icon(Icons.arrow_forward_rounded, size: 15, color: fg),
                  ]
                : [
                    Icon(
                      isWeb
                          ? Icons.download_rounded
                          : Icons.arrow_back_rounded,
                      size: 15,
                      color: fg,
                    ),
                    const SizedBox(width: 5),
                    Text(
                      label,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: fg,
                      ),
                    ),
                  ],
          ),
        ),
      );
    });
  }

  Widget _buildWebUploadButton(BuildContext context) {
    var uploadButtonTapPosition = RelativeRect.fill;
    final isUploadFolder =
        (bind.mainGetLocalOption(key: 'upload-folder-button') == 'Y').obs;
    return Obx(() => SizedBox(
          height: 30,
          child: ElevatedButton.icon(
            style: ButtonStyle(
              elevation: const WidgetStatePropertyAll(0),
              padding: const WidgetStatePropertyAll(
                  EdgeInsets.symmetric(horizontal: 10)),
              backgroundColor: const WidgetStatePropertyAll(_FtColors.accent),
              shape: WidgetStatePropertyAll(RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(6),
              )),
            ),
            onPressed: () => webselectFiles(is_folder: isUploadFolder.value),
            icon: Text(
              translate(
                  isUploadFolder.isTrue ? 'Upload folder' : 'Upload files'),
              style: const TextStyle(color: Colors.white, fontSize: 12),
            ),
            label: InkWell(
              onTapDown: (e) {
                final x = e.globalPosition.dx;
                final y = e.globalPosition.dy;
                uploadButtonTapPosition = RelativeRect.fromLTRB(x, y, x, y);
              },
              onTap: () async {
                final value = await showMenu<bool>(
                  context: context,
                  position: uploadButtonTapPosition,
                  items: [
                    PopupMenuItem<bool>(
                      value: false,
                      child: Text(translate('Upload files')),
                    ),
                    PopupMenuItem<bool>(
                      value: true,
                      child: Text(translate('Upload folder')),
                    ),
                  ],
                );
                if (value != null) {
                  isUploadFolder.value = value;
                  bind.mainSetLocalOption(
                    key: 'upload-folder-button',
                    value: value ? 'Y' : '',
                  );
                  webselectFiles(is_folder: value);
                }
              },
              child: const Icon(Icons.arrow_drop_down, color: Colors.white),
            ),
          ),
        ));
  }

  Widget _buildToolbarRow(BuildContext context) {
    return Container(
      height: 40,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        color: _FtColors.toolbarBg(context),
        border: Border(
          bottom: BorderSide(color: _FtColors.border(context), width: 1),
        ),
      ),
      child: Row(
        children: [
          Obx(() => _CompactIconBtn(
                icon: Icons.arrow_back_rounded,
                tooltip: translate('Back'),
                enabled: controller.history.isNotEmpty,
                onPressed: () {
                  selectedItems.clear();
                  controller.goBack();
                },
              )),
          _CompactIconBtn(
            icon: Icons.arrow_upward_rounded,
            tooltip: translate('Parent directory'),
            onPressed: () {
              selectedItems.clear();
              controller.goToParentDirectory();
            },
          ),
          _CompactIconBtn(
            icon: Icons.refresh_rounded,
            tooltip: translate('Refresh File'),
            onPressed: () => controller.refresh(),
          ),
          Container(
            width: 1,
            height: 16,
            margin: const EdgeInsets.symmetric(horizontal: 5),
            color: _FtColors.border(context),
          ),
          Obx(() => _CompactIconBtn(
                icon: Icons.create_new_folder_outlined,
                tooltip: translate('Create Folder'),
                enabled: !_isWindowsThisPc,
                onPressed: _showCreateFolderDialog,
              )),
          Obx(() => _CompactIconBtn(
                icon: Icons.delete_outline_rounded,
                tooltip: translate('Delete'),
                enabled: SelectedItems.valid(selectedItems.items),
                onPressed: () async {
                  await controller.removeAction(selectedItems);
                  selectedItems.clear();
                },
              )),
          const SizedBox(width: 6),
          Expanded(
            child: Container(
              height: 28,
              padding: const EdgeInsets.symmetric(horizontal: 6),
              decoration: BoxDecoration(
                color: _FtColors.cardBg(context),
                borderRadius: BorderRadius.circular(5),
                border: Border.all(color: _FtColors.border(context), width: 1),
              ),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  _locationStatus.value =
                      _locationStatus.value == LocationStatus.bread
                          ? LocationStatus.pathLocation
                          : LocationStatus.bread;
                  Future.delayed(Duration.zero, () {
                    if (_locationStatus.value == LocationStatus.pathLocation) {
                      _locationNode.requestFocus();
                    }
                  });
                },
                child: Obx(() => _locationStatus.value == LocationStatus.bread
                    ? buildBread()
                    : buildPathLocation()),
              ),
            ),
          ),
          const SizedBox(width: 4),
          Obx(() {
            if (_locationStatus.value == LocationStatus.fileSearchBar) {
              return _CompactIconBtn(
                icon: Icons.close_rounded,
                tooltip: translate('Clear'),
                onPressed: () {
                  onSearchText("", isLocal);
                  _locationStatus.value = LocationStatus.bread;
                },
              );
            }
            return _CompactIconBtn(
              icon: Icons.search_rounded,
              tooltip: translate('Search'),
              onPressed: () {
                _locationStatus.value = LocationStatus.fileSearchBar;
                Future.delayed(
                    Duration.zero, () => _locationNode.requestFocus());
              },
            );
          }),
          _buildMoreMenuButton(context),
        ],
      ),
    );
  }

  void _showCreateFolderDialog() {
    final name = TextEditingController();
    String? errorText;
    _ffi.dialogManager.show((setState, close, context) {
      name.addListener(() {
        if (errorText != null) {
          setState(() {
            errorText = null;
          });
        }
      });
      submit() {
        if (name.value.text.isNotEmpty) {
          if (!PathUtil.validName(
              name.value.text, controller.options.value.isWindows)) {
            setState(() {
              errorText = translate("Invalid folder name");
            });
            return;
          }
          controller.createDir(PathUtil.join(
            controller.directory.value.path,
            name.value.text,
            controller.options.value.isWindows,
          ));
          close();
        }
      }

      cancel() => close(false);
      return CustomAlertDialog(
        title: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.create_new_folder_outlined,
                color: _FtColors.accent),
            Text(translate("Create Folder")).paddingOnly(left: 10),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextFormField(
              decoration: InputDecoration(
                labelText: translate("Please enter the folder name"),
                errorText: errorText,
              ),
              controller: name,
              autofocus: true,
            ).workaroundFreezeLinuxMint(),
          ],
        ),
        actions: [
          dialogButton(
            "Cancel",
            icon: const Icon(Icons.close_rounded),
            onPressed: cancel,
            isOutline: true,
          ),
          dialogButton(
            "Ok",
            icon: const Icon(Icons.done_rounded),
            onPressed: submit,
          ),
        ],
        onSubmit: submit,
        onCancel: cancel,
      );
    });
  }

  Widget _buildMoreMenuButton(BuildContext context) {
    var menuPos = RelativeRect.fill;
    return Listener(
      onPointerDown: (e) {
        final x = e.position.dx;
        final y = e.position.dy;
        menuPos = RelativeRect.fromLTRB(x, y, x, y);
      },
      child: _CompactIconBtn(
        icon: Icons.more_vert_rounded,
        tooltip: translate('More'),
        onPressed: () {
          final isWin = controller.options.value.isWindows;
          final items = <MenuEntryBase<String>>[
            MenuEntrySwitch<String>(
              switchType: SwitchType.scheckbox,
              text: translate("Show Hidden Files"),
              getter: () async => controller.options.value.showHidden,
              setter: (bool v) async => controller.toggleShowHidden(),
              padding: kDesktopMenuPadding,
              dismissOnClicked: true,
            ),
            MenuEntryDivider<String>(),
            if (isWin)
              MenuEntryButton<String>(
                childBuilder: (style) =>
                    Text(translate("This PC"), style: style),
                proc: () {
                  selectedItems.clear();
                  controller.goToThisPc();
                },
                padding: kDesktopMenuPadding,
                dismissOnClicked: true,
              ),
            MenuEntryButton<String>(
              childBuilder: (style) => Text(translate("Home"), style: style),
              proc: () {
                selectedItems.clear();
                controller.goToHomeDirectory();
              },
              padding: kDesktopMenuPadding,
              dismissOnClicked: true,
            ),
            MenuEntryDivider<String>(),
            MenuEntryButton<String>(
              childBuilder: (style) =>
                  Text(translate("Select All"), style: style),
              proc: () => selectedItems.selectAll(_visibleEntries()),
              padding: kDesktopMenuPadding,
              dismissOnClicked: true,
            ),
            MenuEntryButton<String>(
              childBuilder: (style) =>
                  Text(translate("Unselect All"), style: style),
              proc: () => selectedItems.clear(),
              padding: kDesktopMenuPadding,
              dismissOnClicked: true,
            ),
          ];
          mod_menu.showMenu(
            context: context,
            position: menuPos,
            items: items
                .map(
                  (e) => e.build(
                    context,
                    MenuConfig(
                      commonColor: CustomPopupMenuTheme.commonColor,
                      height: CustomPopupMenuTheme.height,
                      dividerHeight: CustomPopupMenuTheme.dividerHeight,
                    ),
                  ),
                )
                .expand((i) => i)
                .toList(),
            elevation: 8,
          );
        },
      ),
    );
  }

  Widget _buildFileList(BuildContext context) {
    return ListSearchActionListener(
      node: _keyboardNode,
      buffer: _listSearchBuffer,
      onNext: (buffer) {
        final entries = _visibleEntries();
        var skipCount = 0;
        if (selectedItems.items.isNotEmpty) {
          final index = entries.indexOf(selectedItems.items.first);
          if (index < 0) return;
          skipCount = index + 1;
        }
        var searchResult = entries.skip(skipCount).where(
            (e) => _entryDisplayName(e).toLowerCase().startsWith(buffer));
        if (searchResult.isEmpty) {
          searchResult = entries.where(
              (e) => _entryDisplayName(e).toLowerCase().startsWith(buffer));
        }
        if (searchResult.isEmpty) {
          selectedItems.clear();
          return;
        }
        _jumpToEntry(searchResult.first, entries);
      },
      onSearch: (buffer) {
        final entries = _visibleEntries();
        final searchResult = entries
            .where((e) => _entryDisplayName(e).toLowerCase().startsWith(buffer));
        selectedItems.clear();
        if (searchResult.isEmpty) return;
        _jumpToEntry(searchResult.first, entries);
      },
      child: Obx(() {
        // Observe options (showHidden / isWindows), directory, searchText, sortBy
        controller.options.value;
        controller.sortBy.value;
        final visible = _visibleEntries();
        return Column(
          children: [
            _buildTableHeader(context, visible),
            Expanded(
              child: visible.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.folder_open_outlined,
                            size: 28,
                            color: _FtColors.textMuted(context),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            translate('Empty Directory'),
                            style: TextStyle(
                              fontSize: 12.5,
                              color: _FtColors.textMuted(context),
                            ),
                          ),
                        ],
                      ),
                    )
                  : ListView.builder(
                      controller: _fileListScrollController,
                      itemExtent: _kFtRowHeight,
                      itemCount: visible.length,
                      itemBuilder: (context, index) =>
                          _buildFileRow(context, visible[index], visible),
                    ),
            ),
          ],
        );
      }),
    );
  }

  Widget _buildTableHeader(BuildContext context, List<Entry> visible) {
    final selectable =
        visible.where((e) => !e.isDrive).toList(growable: false);
    return Container(
      height: _kFtHeaderHeight,
      decoration: BoxDecoration(
        color: _FtColors.tableHeaderBg(context),
        border: Border(
          bottom: BorderSide(color: _FtColors.border(context), width: 1),
        ),
      ),
      child: Row(
        children: [
          SizedBox(
            width: _kFtCheckboxColWidth,
            child: Center(
              child: Obx(() {
                final selectedSet = selectedItems.items.toSet();
                final allSelected = selectable.isNotEmpty &&
                    selectable.every(selectedSet.contains);
                final someSelected = !allSelected &&
                    selectable.any(selectedSet.contains);
                return SizedBox(
                  width: 18,
                  height: 18,
                  child: Checkbox(
                    tristate: true,
                    value: allSelected ? true : (someSelected ? null : false),
                    onChanged: selectable.isEmpty
                        ? null
                        : (_) {
                            if (allSelected) {
                              selectedItems.clear();
                            } else {
                              selectedItems.selectAll(selectable);
                            }
                          },
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    visualDensity: VisualDensity.compact,
                    side: BorderSide(
                      color: _FtColors.textMuted(context),
                      width: 1.3,
                    ),
                    activeColor: _FtColors.accent,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(3.5),
                    ),
                  ),
                );
              }),
            ),
          ),
          Expanded(
            child: _buildSortHeaderCell(context, SortBy.name, translate('Name')),
          ),
          SizedBox(
            width: _kFtModifiedColWidth,
            child: _buildSortHeaderCell(
                context, SortBy.modified, translate('Modified')),
          ),
          SizedBox(
            width: _kFtTypeColWidth,
            child: _buildSortHeaderCell(context, SortBy.type, translate('Type')),
          ),
          SizedBox(
            width: _kFtSizeColWidth,
            child: _buildSortHeaderCell(
              context,
              SortBy.size,
              translate('Size'),
              alignRight: true,
            ),
          ),
          const SizedBox(width: 8),
        ],
      ),
    );
  }

  Widget _buildSortHeaderCell(
    BuildContext context,
    SortBy sortBy,
    String title, {
    bool alignRight = false,
  }) {
    return Obx(() {
      controller.directory.value;
      final isActive = controller.sortBy.value == sortBy;
      final asc = controller.sortAscending;
      return InkWell(
        onTap: () {
          final nextAsc = isActive ? !asc : true;
          controller.changeSortStyle(sortBy, isLocal: isLocal, ascending: nextAsc);
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Row(
            mainAxisAlignment:
                alignRight ? MainAxisAlignment.end : MainAxisAlignment.start,
            children: [
              Flexible(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: isActive ? FontWeight.w600 : FontWeight.w500,
                    color: isActive
                        ? _FtColors.textPrimary(context)
                        : _FtColors.textSecondary(context),
                  ),
                ),
              ),
              if (isActive) ...[
                const SizedBox(width: 2),
                Icon(
                  asc
                      ? Icons.keyboard_arrow_up_rounded
                      : Icons.keyboard_arrow_down_rounded,
                  size: 15,
                  color: _FtColors.accent,
                ),
              ],
            ],
          ),
        ),
      );
    });
  }

  Widget _buildEntryIcon(BuildContext context, Entry entry) {
    if (entry.isDrive) {
      return Icon(
        Icons.storage_rounded,
        size: 17,
        color: _FtColors.isDark(context)
            ? const Color(0xFF94A3B8)
            : const Color(0xFF475569),
      );
    }
    if (entry.isQuickAccess) {
      switch (entry.name) {
        case 'Documents':
          return const Icon(Icons.description_rounded,
              size: 17, color: Color(0xFF6366F1));
        case 'Desktop':
          return const Icon(Icons.desktop_windows_rounded,
              size: 17, color: Color(0xFF0EA5E9));
        case 'Pictures':
          return const Icon(Icons.image_rounded,
              size: 17, color: Color(0xFF0284C7));
        case 'Videos':
          return const Icon(Icons.movie_rounded,
              size: 17, color: Color(0xFF7C3AED));
        case 'Music':
          return const Icon(Icons.music_note_rounded,
              size: 17, color: Color(0xFFEC4899));
        case 'Downloads':
          return const Icon(Icons.download_for_offline_rounded,
              size: 17, color: Color(0xFF10B981));
      }
    }
    if (entry.isDirectory) {
      return const Icon(Icons.folder_rounded,
          size: 18, color: _FtColors.folderAmber);
    }
    return Icon(
      Icons.insert_drive_file_outlined,
      size: 17,
      color: _FtColors.textSecondary(context),
    );
  }

  Widget _buildFileRow(BuildContext context, Entry entry, List<Entry> visible) {
    final displayName = _entryDisplayName(entry);
    final modifiedStr = entry.isDrive || entry.modifiedTime == 0
        ? '--'
        : _formatEntryTime(entry.lastModified());
    final typeStr = _entryTypeLabel(entry);
    final sizeStr =
        entry.isFile ? readableFileSize(entry.size.toDouble()) : '--';
    var secondaryPosition = RelativeRect.fromLTRB(0, 0, 0, 0);

    void onRowTap() {
      _keyboardNode.requestFocus();
      if (_checkDoubleClick(entry)) {
        if (entry.isDrive || entry.isDirectory) {
          _openEntry(entry);
        }
        return;
      }
      if (!entry.isDrive) {
        _onSelectedChanged(selectedItems, visible, entry);
      }
    }

    void onCheckboxToggle() {
      if (entry.isDrive) return;
      _keyboardNode.requestFocus();
      if (selectedItems.items.contains(entry)) {
        selectedItems.remove(entry);
      } else {
        selectedItems.add(entry);
      }
    }

    void onSecondaryTap() {
      final menuItems = <mod_menu.PopupMenuItem<dynamic>>[
        if (entry.isDrive || entry.isDirectory)
          mod_menu.PopupMenuItem(
            height: CustomPopupMenuTheme.height,
            onTap: () => _openEntry(entry),
            child: Text(translate('Open')),
          ),
        if (!entry.isDrive)
          mod_menu.PopupMenuItem(
            height: CustomPopupMenuTheme.height,
            onTap: () {
              if (!selectedItems.items.contains(entry)) {
                selectedItems.clear();
                selectedItems.add(entry);
              }
              _triggerSend(selectedItems);
            },
            child: Text(translate(isWeb && !isLocal ? 'Download' : 'Send')),
          ),
        if (!entry.isDrive &&
            !entry.isQuickAccess &&
            versionCmp(_ffi.ffiModel.pi.version, "1.3.0") >= 0)
          mod_menu.PopupMenuItem(
            height: CustomPopupMenuTheme.height,
            onTap: () => controller.renameAction(entry, isLocal),
            child: Text(translate('Rename')),
          ),
        if (!entry.isDrive && !entry.isQuickAccess)
          mod_menu.PopupMenuItem(
            height: CustomPopupMenuTheme.height,
            onTap: () async {
              if (!selectedItems.items.contains(entry)) {
                selectedItems.clear();
                selectedItems.add(entry);
              }
              await controller.removeAction(selectedItems);
              selectedItems.clear();
            },
            child: Text(
              translate('Delete'),
              style: const TextStyle(color: _FtColors.danger),
            ),
          ),
      ];
      if (menuItems.isNotEmpty) {
        _rightClickEntry.value = entry;
        final future = mod_menu.showMenu(
          context: context,
          position: secondaryPosition,
          items: menuItems,
        );
        future.whenComplete(() => _rightClickEntry.value = null);
      }
    }

    return _HoverableFileRow(
      key: ValueKey('${entry.path}_${entry.name}'),
      isSelectedGetter: () => selectedItems.items.contains(entry),
      isContextTargetGetter: () => _rightClickEntry.value == entry,
      onTap: onRowTap,
      onSecondaryTapDown: (details) {
        secondaryPosition = RelativeRect.fromLTRB(
          details.globalPosition.dx,
          details.globalPosition.dy,
          details.globalPosition.dx,
          details.globalPosition.dy,
        );
      },
      onSecondaryTap: onSecondaryTap,
      child: Row(
        children: [
          // Checkbox cell
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: entry.isDrive ? null : onCheckboxToggle,
            child: SizedBox(
              width: _kFtCheckboxColWidth,
              height: _kFtRowHeight,
              child: Center(
                child: Obx(() {
                  final checked = selectedItems.items.contains(entry);
                  return SizedBox(
                    width: 18,
                    height: 18,
                    child: Checkbox(
                      value: checked,
                      onChanged: entry.isDrive ? null : (_) => onCheckboxToggle(),
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      visualDensity: VisualDensity.compact,
                      side: BorderSide(
                        color: entry.isDrive
                            ? _FtColors.border(context)
                            : _FtColors.textMuted(context),
                        width: 1.25,
                      ),
                      activeColor: _FtColors.accent,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(3.5),
                      ),
                    ),
                  );
                }),
              ),
            ),
          ),
          // Name cell
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Tooltip(
                waitDuration: const Duration(milliseconds: 500),
                message: displayName,
                child: Row(
                  children: [
                    _buildEntryIcon(context, entry),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        displayName.nonBreaking,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          color: _FtColors.textPrimary(context),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          // Modified date cell
          SizedBox(
            width: _kFtModifiedColWidth,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Text(
                modifiedStr,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  color: _FtColors.textSecondary(context),
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
          // Type cell
          SizedBox(
            width: _kFtTypeColWidth,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Text(
                typeStr,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  color: _FtColors.textSecondary(context),
                ),
              ),
            ),
          ),
          // Size cell
          SizedBox(
            width: _kFtSizeColWidth,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Text(
                sizeStr,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.right,
                style: TextStyle(
                  fontSize: 11.5,
                  color: _FtColors.textSecondary(context),
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
        ],
      ),
    );
  }

  onSearchText(String searchText, bool isLocal) {
    selectedItems.clear();
    _searchText.value = searchText;
  }

  void _jumpToEntry(Entry entry, List<Entry> entries) {
    final index = entries.indexOf(entry);
    if (index == -1) return;
    selectedItems.clear();
    if (_fileListScrollController.hasClients) {
      final offset = min(
        max(_fileListScrollController.position.minScrollExtent,
            index * _kFtRowHeight),
        _fileListScrollController.position.maxScrollExtent,
      );
      _fileListScrollController.jumpTo(offset);
    }
    selectedItems.add(entry);
  }

  KeyEventResult _onFileListKeyEvent(FocusNode node, KeyEvent event) {
    if (!_keyboardNode.hasPrimaryFocus) return KeyEventResult.ignored;
    for (final binding in _fileListKeyBindings().entries) {
      if (binding.key.accepts(event, HardwareKeyboard.instance)) {
        binding.value();
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  Map<ShortcutActivator, VoidCallback> _fileListKeyBindings() {
    int all() => _visibleEntries().length;
    return {
      const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
          _moveSelectionByKey(-1, false),
      const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
          _moveSelectionByKey(1, false),
      const SingleActivator(LogicalKeyboardKey.arrowUp, shift: true): () =>
          _moveSelectionByKey(-1, true),
      const SingleActivator(LogicalKeyboardKey.arrowDown, shift: true): () =>
          _moveSelectionByKey(1, true),
      const SingleActivator(LogicalKeyboardKey.arrowLeft): () {},
      const SingleActivator(LogicalKeyboardKey.arrowRight): () {},
      const SingleActivator(LogicalKeyboardKey.pageUp): () =>
          _moveSelectionByKey(_pageDelta(false), false),
      const SingleActivator(LogicalKeyboardKey.pageDown): () =>
          _moveSelectionByKey(_pageDelta(true), false),
      const SingleActivator(LogicalKeyboardKey.home): () =>
          _moveSelectionByKey(-all(), false),
      const SingleActivator(LogicalKeyboardKey.end): () =>
          _moveSelectionByKey(all(), false),
      const SingleActivator(LogicalKeyboardKey.pageUp, shift: true): () =>
          _moveSelectionByKey(_pageDelta(false), true),
      const SingleActivator(LogicalKeyboardKey.pageDown, shift: true): () =>
          _moveSelectionByKey(_pageDelta(true), true),
      const SingleActivator(LogicalKeyboardKey.home, shift: true): () =>
          _moveSelectionByKey(-all(), true),
      const SingleActivator(LogicalKeyboardKey.end, shift: true): () =>
          _moveSelectionByKey(all(), true),
      const SingleActivator(LogicalKeyboardKey.enter): _openSelectedDirectory,
      const SingleActivator(LogicalKeyboardKey.numpadEnter):
          _openSelectedDirectory,
    };
  }

  void _openSelectedDirectory() {
    final items = selectedItems.items;
    if (items.length != 1 || items.first.isFile) return;
    _openEntry(items.first);
  }

  int _pageDelta(bool down) {
    final entries = _visibleEntries();
    final items = selectedItems.items;
    final index = items.isEmpty ? -1 : entries.indexOf(items.last);
    final position = _fileListScrollController.position;
    final first = (position.pixels / _kFtRowHeight).ceil();
    final last = ((position.pixels + position.viewportDimension) / _kFtRowHeight)
            .floor() -
        1;
    return pageDelta(
        index >= 0 ? index : (down ? -1 : entries.length), first, last, down);
  }

  void _moveSelectionByKey(int delta, bool extend) {
    final entries = _visibleEntries();
    final selection =
        navigateSelection(entries, selectedItems.items, delta, extend);
    if (selection.isEmpty) return;
    selectedItems.items.assignAll(selection.where((e) => !e.isDrive));
    if (!_fileListScrollController.hasClients) return;
    final position = _fileListScrollController.position;
    final top = entries.indexOf(selection.last) * _kFtRowHeight;
    final bottom = top + _kFtRowHeight;
    if (top < position.pixels) {
      _fileListScrollController.jumpTo(top);
    } else if (bottom > position.pixels + position.viewportDimension) {
      _fileListScrollController.jumpTo(bottom - position.viewportDimension);
    }
  }

  void _onSelectedChanged(
      SelectedItems selectedItems, List<Entry> entries, Entry entry) {
    final isCtrlDown = HardwareKeyboard.instance.isControlPressed ||
        (isMacOS && HardwareKeyboard.instance.isMetaPressed);
    final isShiftDown = HardwareKeyboard.instance.isShiftPressed;
    if (isCtrlDown) {
      if (selectedItems.items.contains(entry)) {
        selectedItems.remove(entry);
      } else {
        selectedItems.add(entry);
      }
    } else if (isShiftDown) {
      final List<int> indexGroup = [];
      for (var selected in selectedItems.items) {
        indexGroup.add(entries.indexOf(selected));
      }
      indexGroup.add(entries.indexOf(entry));
      indexGroup.removeWhere((e) => e == -1);
      if (indexGroup.isNotEmpty) {
        final maxIndex = indexGroup.reduce(max);
        final minIndex = indexGroup.reduce(min);
        selectedItems.clear();
        entries
            .getRange(minIndex, maxIndex + 1)
            .forEach((e) => selectedItems.add(e));
      }
    } else {
      selectedItems.clear();
      selectedItems.add(entry);
    }
  }

  bool _checkDoubleClick(Entry entry) {
    final current = DateTime.now().millisecondsSinceEpoch;
    final elapsed = current - _lastClickTime;
    _lastClickTime = current;
    if (_lastClickEntry == entry) {
      if (elapsed < bind.getDoubleClickTime()) {
        return true;
      }
    } else {
      _lastClickEntry = entry;
    }
    return false;
  }

  Widget buildBread() {
    final items = getPathBreadCrumbItems(isLocal, (list) {
      var target = "";
      for (var item in list) {
        target = PathUtil.join(target, item, controller.options.value.isWindows);
      }
      selectedItems.clear();
      controller.openDirectory(target);
    });

    return Row(
      key: _locationBarKey,
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Expanded(
          child: items.isEmpty
              ? const SizedBox.shrink()
              : Listener(
                  onPointerSignal: (e) {
                    if (e is PointerScrollEvent &&
                        _breadCrumbScroller.hasClients) {
                      final sc = _breadCrumbScroller;
                      final scale = isWindows ? 2 : 4;
                      final next = (sc.offset + e.scrollDelta.dy / scale)
                          .clamp(sc.position.minScrollExtent,
                              sc.position.maxScrollExtent);
                      sc.jumpTo(next);
                    }
                  },
                  child: BreadCrumb(
                    items: items,
                    divider: Icon(
                      Icons.chevron_right_rounded,
                      size: 16,
                      color: _FtColors.textMuted(context),
                    ),
                    overflow: ScrollableOverflow(
                      controller: _breadCrumbScroller,
                    ),
                  ),
                ),
        ),
        InkWell(
          borderRadius: BorderRadius.circular(4),
          onTap: _openQuickPathDropdown,
          child: Padding(
            padding: const EdgeInsets.all(2),
            child: Icon(
              Icons.keyboard_arrow_down_rounded,
              size: 18,
              color: _FtColors.textSecondary(context),
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _openQuickPathDropdown() async {
    final renderBox =
        _locationBarKey.currentContext?.findRenderObject() as RenderBox?;
    if (renderBox == null) return;
    final size = renderBox.size;
    final offset = renderBox.localToGlobal(Offset.zero);
    final x = offset.dx;
    final y = offset.dy + size.height + 4;

    final isPeerWindows = controller.options.value.isWindows;
    final List<MenuEntryBase> menuItems = [
      MenuEntryButton(
        childBuilder: (TextStyle? style) => isPeerWindows
            ? buildWindowsThisPC(context, style)
            : Text('/', style: style),
        proc: () {
          selectedItems.clear();
          controller.openDirectory('/');
        },
        dismissOnClicked: true,
      ),
    ];

    if (isPeerWindows && controller.homePath.isNotEmpty) {
      menuItems.add(MenuEntryDivider());
      for (final item in _quickAccessEntries(requireThisPc: false)) {
        menuItems.add(MenuEntryButton(
          childBuilder: (TextStyle? style) => Row(
            children: [
              _buildEntryIcon(context, item),
              const SizedBox(width: 8),
              Text(_entryDisplayName(item), style: style),
            ],
          ),
          proc: () => _openEntry(item),
          dismissOnClicked: true,
        ));
      }
    }

    if (isPeerWindows) {
      menuItems.add(MenuEntryDivider());
      var loadingTag = "";
      if (!isLocal) {
        loadingTag = _ffi.dialogManager.showLoading(translate("Waiting"));
      }
      try {
        final showHidden = controller.options.value.showHidden;
        final fd =
            await controller.fileFetcher.fetchDirectory("/", isLocal, showHidden);
        for (var entry in fd.entries) {
          menuItems.add(MenuEntryButton(
            childBuilder: (TextStyle? style) => Row(
              children: [
                Icon(Icons.storage_rounded,
                    size: 16, color: _FtColors.textSecondary(context)),
                const SizedBox(width: 8),
                Text('(${entry.name})', style: style),
              ],
            ),
            proc: () {
              selectedItems.clear();
              controller.openDirectory('${entry.name}\\');
            },
            dismissOnClicked: true,
          ));
        }
      } catch (e) {
        debugPrint("buildBread fetchDirectory err=$e");
      } finally {
        if (!isLocal) {
          _ffi.dialogManager.dismissByTag(loadingTag);
        }
      }
    }
    if (!mounted) return;
    mod_menu.showMenu(
      context: context,
      position: RelativeRect.fromLTRB(x, y, x, y),
      elevation: 6,
      items: menuItems
          .map((e) => e.build(
                context,
                MenuConfig(
                  commonColor: CustomPopupMenuTheme.commonColor,
                  height: CustomPopupMenuTheme.height,
                  dividerHeight: CustomPopupMenuTheme.dividerHeight,
                  boxWidth: max(size.width, 180),
                ),
              ))
          .expand((i) => i)
          .toList(),
    );
  }

  List<BreadCrumbItem> getPathBreadCrumbItems(
      bool isLocal, void Function(List<String>) onPressed) {
    final currentPath = controller.directory.value.path;
    final breadCrumbList = <BreadCrumbItem>[];
    final isWin = controller.options.value.isWindows;
    final btnStyle = ButtonStyle(
      minimumSize: const WidgetStatePropertyAll(Size(0, 22)),
      padding:
          const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 5)),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      foregroundColor: WidgetStatePropertyAll(_FtColors.textPrimary(context)),
      textStyle: const WidgetStatePropertyAll(TextStyle(fontSize: 12)),
    );

    if (isWin && currentPath == '/') {
      breadCrumbList.add(BreadCrumbItem(
        content: TextButton(
          style: btnStyle,
          onPressed: () => onPressed(['/']),
          child: buildWindowsThisPC(
            context,
            TextStyle(fontSize: 12, color: _FtColors.textPrimary(context)),
          ),
        ),
      ));
    } else if (currentPath.isNotEmpty) {
      if (isWin) {
        breadCrumbList.add(BreadCrumbItem(
          content: TextButton(
            style: btnStyle,
            onPressed: () => onPressed(['/']),
            child: Text(translate('This PC')),
          ),
        ));
      }
      final list = PathUtil.split(currentPath, isWin);
      breadCrumbList.addAll(
        list.asMap().entries.map(
              (e) => BreadCrumbItem(
                content: TextButton(
                  style: btnStyle,
                  onPressed: () => onPressed(list.sublist(0, e.key + 1)),
                  child: Text(e.value),
                ),
              ),
            ),
      );
    }
    return breadCrumbList;
  }

  breadCrumbScrollToEnd() {
    Future.delayed(const Duration(milliseconds: 200), () {
      if (_breadCrumbScroller.hasClients) {
        _breadCrumbScroller.animateTo(
          _breadCrumbScroller.position.maxScrollExtent,
          duration: const Duration(milliseconds: 200),
          curve: Curves.fastLinearToSlowEaseIn,
        );
      }
    });
  }

  Widget buildPathLocation() {
    final isSearch = _locationStatus.value == LocationStatus.fileSearchBar;
    final text =
        isSearch ? _searchText.value : controller.directory.value.path;
    final textController = TextEditingController(text: text)
      ..selection = TextSelection.collapsed(offset: text.length);
    return Row(
      children: [
        Icon(
          isSearch ? Icons.search_rounded : Icons.folder_outlined,
          size: 15,
          color: _FtColors.textSecondary(context),
        ),
        const SizedBox(width: 5),
        Expanded(
          child: TextField(
            focusNode: _locationNode,
            style: TextStyle(
              fontSize: 12,
              color: _FtColors.textPrimary(context),
            ),
            decoration: InputDecoration(
              border: InputBorder.none,
              isDense: true,
              contentPadding: EdgeInsets.zero,
              hintText: isSearch ? translate('Search') : null,
              hintStyle: TextStyle(
                fontSize: 12,
                color: _FtColors.textMuted(context),
              ),
            ),
            controller: textController,
            onSubmitted: (path) {
              if (!isSearch) {
                selectedItems.clear();
                controller.openDirectory(path);
              }
            },
            onChanged: isSearch
                ? (searchText) => onSearchText(searchText, isLocal)
                : null,
          ).workaroundFreezeLinuxMint(),
        ),
      ],
    );
  }
}

class _HoverableFileRow extends StatefulWidget {
  final bool Function() isSelectedGetter;
  final bool Function() isContextTargetGetter;
  final VoidCallback onTap;
  final GestureTapDownCallback onSecondaryTapDown;
  final VoidCallback onSecondaryTap;
  final Widget child;

  const _HoverableFileRow({
    Key? key,
    required this.isSelectedGetter,
    required this.isContextTargetGetter,
    required this.onTap,
    required this.onSecondaryTapDown,
    required this.onSecondaryTap,
    required this.child,
  }) : super(key: key);

  @override
  State<_HoverableFileRow> createState() => _HoverableFileRowState();
}

class _HoverableFileRowState extends State<_HoverableFileRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        onSecondaryTapDown: widget.onSecondaryTapDown,
        onSecondaryTap: widget.onSecondaryTap,
        child: Obx(() {
          final selected = widget.isSelectedGetter();
          final ctxTarget = widget.isContextTargetGetter();
          final bg = selected
              ? _FtColors.selectedBg(context)
              : (_hovered ? _FtColors.hoverBg(context) : Colors.transparent);
          return Container(
            height: _kFtRowHeight,
            decoration: BoxDecoration(
              color: bg,
              border: ctxTarget
                  ? Border.all(color: _FtColors.accent, width: 1)
                  : Border(
                      bottom: BorderSide(
                        color: _FtColors.border(context).withOpacity(0.42),
                        width: 0.75,
                      ),
                    ),
            ),
            child: widget.child,
          );
        }),
      ),
    );
  }
}

class _CompactIconBtn extends StatefulWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final bool enabled;
  final double size;
  final double iconSize;
  final Color? color;

  const _CompactIconBtn({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.enabled = true,
    this.size = 28,
    this.iconSize = 17,
    this.color,
  });

  @override
  State<_CompactIconBtn> createState() => _CompactIconBtnState();
}

class _CompactIconBtnState extends State<_CompactIconBtn> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final active = widget.enabled && widget.onPressed != null;
    final iconColor = active
        ? (widget.color ?? _FtColors.textPrimary(context))
        : _FtColors.textMuted(context).withOpacity(0.45);
    final box = MouseRegion(
      cursor: active ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) {
        if (active) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered) setState(() => _hovered = false);
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: active ? widget.onPressed : null,
        child: Container(
          width: widget.size,
          height: widget.size,
          decoration: BoxDecoration(
            color: active && _hovered
                ? _FtColors.hoverBg(context)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(5),
          ),
          alignment: Alignment.center,
          child: Icon(widget.icon, size: widget.iconSize, color: iconColor),
        ),
      ),
    );
    if (widget.tooltip.isEmpty) return box;
    return Tooltip(
      message: widget.tooltip,
      waitDuration: const Duration(milliseconds: 400),
      child: box,
    );
  }
}

class _TransferHeaderAction extends StatefulWidget {
  final IconData icon;
  final String label;
  final bool enabled;
  final VoidCallback onTap;

  const _TransferHeaderAction({
    required this.icon,
    required this.label,
    required this.enabled,
    required this.onTap,
  });

  @override
  State<_TransferHeaderAction> createState() => _TransferHeaderActionState();
}

class _TransferHeaderActionState extends State<_TransferHeaderAction> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final fg = widget.enabled
        ? _FtColors.textSecondary(context)
        : _FtColors.textMuted(context).withOpacity(0.45);
    return MouseRegion(
      cursor:
          widget.enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) {
        if (widget.enabled) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered) setState(() => _hovered = false);
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.enabled ? widget.onTap : null,
        child: Container(
          height: 26,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            color: widget.enabled && _hovered
                ? _FtColors.hoverBg(context)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(5),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(widget.icon, size: 14, color: fg),
              const SizedBox(width: 4),
              Text(
                widget.label,
                style: TextStyle(
                  fontSize: 12,
                  color: fg,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Selection after a navigation key moves it by [delta] rows. A shift range is
/// returned ordered from its anchor to the moved end, so the first and last
/// items of [selected] stand for those two ends on the next press without
/// separate state.
@visibleForTesting
List<Entry> navigateSelection(
    List<Entry> entries, List<Entry> selected, int delta, bool extend) {
  if (entries.isEmpty) return [];
  final current = selected.isEmpty ? -1 : entries.indexOf(selected.last);
  // With nothing selected, moving down starts above the first row and moving
  // up below the last one, as the Sciter grid did.
  final lead = current >= 0 ? current : (delta > 0 ? -1 : entries.length);
  final next = (lead + delta).clamp(0, entries.length - 1);
  if (!extend || current < 0) return [entries[next]];
  final first = entries.indexOf(selected.first);
  final anchor = first < 0 ? current : first;
  final step = next < anchor ? -1 : 1;
  return [for (var i = anchor; i != next + step; i += step) entries[i]];
}

/// Rows a PageUp/PageDown press moves from [lead] while rows [first]..[last]
/// are fully visible: to that edge first, then a page further, as list views
/// do.
@visibleForTesting
int pageDelta(int lead, int first, int last, bool down) {
  final page = max(1, last - first);
  if (down) return lead < last ? last - lead : page;
  return lead > first ? first - lead : -page;
}

Widget buildWindowsThisPC(BuildContext context, [TextStyle? textStyle]) {
  final color = Theme.of(context).iconTheme.color?.withOpacity(0.75);
  return Row(mainAxisSize: MainAxisSize.min, children: [
    Icon(Icons.computer_rounded, size: 16, color: color),
    const SizedBox(width: 6),
    Text(translate('This PC'), style: textStyle)
  ]);
}
