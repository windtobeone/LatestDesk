import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:auto_size_text/auto_size_text.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/common/widgets/animated_rotation_widget.dart';
import 'package:flutter_hbb/common/widgets/autocomplete.dart';
import 'package:flutter_hbb/common/widgets/custom_password.dart';
import 'package:flutter_hbb/common/widgets/login.dart';
import 'package:flutter_hbb/common/widgets/peer_tab_page.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/pages/connection_page.dart';
import 'package:flutter_hbb/desktop/pages/desktop_setting_page.dart';
import 'package:flutter_hbb/desktop/pages/desktop_tab_page.dart';
import 'package:flutter_hbb/desktop/widgets/update_progress.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/server_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';
import 'package:flutter_hbb/utils/platform_channel.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:window_manager/window_manager.dart';
import 'package:window_size/window_size.dart' as window_size;

class _HomePalette {
  final bool isDark;
  final bool hasBgImage;

  const _HomePalette({required this.isDark, required this.hasBgImage});

  Color get primary =>
      isDark ? const Color(0xFF4C9AFF) : const Color(0xFF2B7DE9);
  Color get primarySoft => primary.withOpacity(isDark ? 0.16 : 0.10);
  Color get sidebarBg =>
      isDark ? const Color(0xFF1A1E26) : const Color(0xFFF7F9FC);
  Color get cardBg => hasBgImage
      ? (isDark
          ? const Color(0xFF222834).withOpacity(0.84)
          : Colors.white.withOpacity(0.88))
      : (isDark ? const Color(0xFF222834) : Colors.white);
  Color get inputBg => hasBgImage
      ? (isDark
          ? const Color(0xFF161A22).withOpacity(0.86)
          : const Color(0xFFF2F5FA).withOpacity(0.92))
      : (isDark ? const Color(0xFF161A22) : const Color(0xFFF2F5FA));
  Color get border =>
      isDark ? const Color(0xFF2F3747) : const Color(0xFFE3E8F1);
  Color get divider =>
      isDark ? const Color(0xFF2A3140) : const Color(0xFFEAEFF7);
  Color get textPrimary =>
      isDark ? const Color(0xFFF3F4F6) : const Color(0xFF111827);
  Color get textSecondary =>
      isDark ? const Color(0xFF9CA3AF) : const Color(0xFF6B7280);
  Color get textMuted =>
      isDark ? const Color(0xFF6B7280) : const Color(0xFF9CA3AF);
}

class DesktopHomePage extends StatefulWidget {
  const DesktopHomePage({Key? key}) : super(key: key);

  static final RxBool rightPaneSettingsOpen = false.obs;
  static final Rx<SettingsTabKey> rightPaneSettingsTab =
      SettingsTabKey.general.obs;

  static void openInlineSettings([SettingsTabKey? tab]) {
    if (tab != null) {
      rightPaneSettingsTab.value = tab;
    }
    rightPaneSettingsOpen.value = true;
    if (tab != null) {
      DesktopSettingPage.jumpToTabIfMounted(tab);
    }
  }

  static void closeInlineSettings() {
    rightPaneSettingsOpen.value = false;
  }

  static void toggleInlineSettings() {
    if (rightPaneSettingsOpen.value) {
      rightPaneSettingsOpen.value = false;
    } else {
      openInlineSettings();
    }
  }

  @override
  State<DesktopHomePage> createState() => _DesktopHomePageState();
}

const borderColor = Color(0xFF2F65BA);

class _DesktopHomePageState extends State<DesktopHomePage>
    with AutomaticKeepAliveClientMixin, WidgetsBindingObserver {
  final _leftPaneScrollController = ScrollController();
  final _idController = IDTextEditingController();
  final _idEditingController = TextEditingController();
  final FocusNode _idFocusNode = FocusNode();
  final AllPeersLoader _allPeersLoader = AllPeersLoader();

  @override
  bool get wantKeepAlive => true;
  var systemError = '';
  StreamSubscription? _uniLinksSubscription;
  var svcStopped = false.obs;
  var watchIsCanScreenRecording = false;
  var watchIsProcessTrust = false;
  var watchIsInputMonitoring = false;
  var watchIsCanRecordAudio = false;
  Timer? _updateTimer;
  bool isCardClosed = false;

  final RxBool _block = false.obs;

  final GlobalKey _childKey = GlobalKey();

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final isIncomingOnly = bind.isIncomingOnly();
    final bgImage = getDiyBackgroundImage();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final palette = _HomePalette(isDark: isDark, hasBgImage: bgImage != null);

    final rowChild = Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        buildLeftPane(context, palette),
        if (!isIncomingOnly)
          VerticalDivider(width: 1, thickness: 1, color: palette.divider),
        if (!isIncomingOnly) Expanded(child: buildRightPane(context)),
      ],
    );

    Widget content = Container(
      decoration: bgImage != null ? BoxDecoration(image: bgImage) : null,
      child: _buildBlock(child: rowChild),
    );

    if (!isIncomingOnly) {
      content = CallbackShortcuts(
        bindings: <ShortcutActivator, VoidCallback>{
          SingleActivator(
            LogicalKeyboardKey.keyK,
            control: !isMacOS,
            meta: isMacOS,
          ): _focusRemoteIdInput,
          SingleActivator(
            LogicalKeyboardKey.keyL,
            control: !isMacOS,
            meta: isMacOS,
          ): _focusRemoteIdInput,
          SingleActivator(
            LogicalKeyboardKey.keyF,
            control: !isMacOS,
            meta: isMacOS,
          ): _focusPeerSearch,
          if (!bind.isDisableSettings())
            SingleActivator(
              LogicalKeyboardKey.comma,
              control: !isMacOS,
              meta: isMacOS,
            ): DesktopTabPage.onAddSetting,
        },
        child: content,
      );
    }

    return content;
  }

  void _focusRemoteIdInput() {
    _idFocusNode.requestFocus();
    _idEditingController.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _idEditingController.text.length,
    );
  }

  void _focusPeerSearch() {
    if (DesktopHomePage.rightPaneSettingsOpen.value) {
      DesktopHomePage.closeInlineSettings();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        peerSearchFocusNode.requestFocus();
      });
    } else {
      peerSearchFocusNode.requestFocus();
    }
  }

  void _onIdFocusChanged() {
    if (_idFocusNode.hasFocus) {
      if (_allPeersLoader.needLoad) {
        _allPeersLoader.getAllPeers();
      }
      _idEditingController.selection = TextSelection(
        baseOffset: 0,
        extentOffset: _idEditingController.text.length,
      );
    }
  }

  Widget _buildBlock({required Widget child}) {
    return buildRemoteBlock(
        block: _block, mask: true, use: canBeBlocked, child: child);
  }

  Widget buildLeftPane(BuildContext context, _HomePalette palette) {
    final isIncomingOnly = bind.isIncomingOnly();
    final isOutgoingOnly = bind.isOutgoingOnly();
    final bgImage = getDiyBackgroundImage();

    final children = <Widget>[
      if (!isOutgoingOnly) buildPresetPasswordWarning(),
      if (bind.isCustomClient())
        Align(
          alignment: Alignment.center,
          child: loadPowered(context),
        ),
      if (isIncomingOnly)
        Align(
          alignment: Alignment.center,
          child: loadLogo(),
        ),
      if (!bind.isDisableAccount() && !isIncomingOnly)
        buildAccountCard(context, palette),
      if (!isOutgoingOnly)
        buildMyDeviceCard(context, palette)
      else
        buildOutgoingOnlyTip(context, palette),
      if (!isIncomingOnly) buildControlRemotePanel(context, palette),
      Obx(() {
        final helpWidget = buildHelpCards(stateGlobal.updateUrl.value);
        if (isIncomingOnly && isInHomePage()) {
          Future.delayed(const Duration(milliseconds: 300), () {
            if (mounted) _updateWindowSize();
          });
        }
        return helpWidget;
      }),
    ];

    if (isIncomingOnly) {
      children.addAll([
        Divider(height: 16, thickness: 1, color: palette.divider),
        OnlineStatusWidget(
          onSvcStatusChanged: () {
            if (isInHomePage()) {
              Future.delayed(const Duration(milliseconds: 300), () {
                _updateWindowSize();
              });
            }
          },
        ).marginOnly(bottom: 6, right: 6),
      ]);
    }

    final paneChild = Column(
      children: [
        Expanded(
          child: SingleChildScrollView(
            controller: _leftPaneScrollController,
            child: Column(
              key: _childKey,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: children,
            ),
          ),
        ),
        if (!isIncomingOnly) buildBottomStatusBar(context, palette),
      ],
    );

    return ChangeNotifierProvider.value(
      value: gFFI.serverModel,
      child: Container(
        width: 280.0,
        color: bgImage != null ? Colors.transparent : palette.sidebarBg,
        child: bgImage != null
            ? buildGlassPane(
                child: paneChild,
                isDark: palette.isDark,
                opacity: 0.85,
              )
            : paneChild,
      ),
    );
  }

  Widget buildBottomStatusBar(BuildContext context, _HomePalette palette) {
    return Container(
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: palette.divider, width: 1),
        ),
      ),
      padding: const EdgeInsets.only(right: 10),
      child: Material(
        type: MaterialType.transparency,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            const Expanded(
              child: OnlineStatusWidget(),
            ),
            if (!bind.isDisableSettings()) ...[
              Obx(() {
                final active = DesktopHomePage.rightPaneSettingsOpen.value;
                return Tooltip(
                  message: active ? translate('Close') : translate('Settings'),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(6),
                    onTap: DesktopHomePage.toggleInlineSettings,
                    child: Container(
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(
                        color: active
                            ? palette.primarySoft
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Icon(
                        active ? Icons.settings : Icons.settings_outlined,
                        size: 17,
                        color:
                            active ? palette.primary : palette.textSecondary,
                      ),
                    ),
                  ),
                );
              }),
            ],
          ],
        ),
      ),
    );
  }

  Widget buildAccountCard(BuildContext context, _HomePalette palette) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 0),
      child: Obx(() {
        final userName = gFFI.userModel.userName.value;
        final isLoggedIn = userName.isNotEmpty;
        if (!isLoggedIn) {
          return Material(
            color: palette.hasBgImage
                ? palette.cardBg
                : (palette.isDark
                    ? palette.primary.withOpacity(0.10)
                    : palette.primary.withOpacity(0.05)),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
              side: BorderSide(
                color: palette.primary.withOpacity(palette.isDark ? 0.35 : 0.25),
                width: 1,
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () => loginDialog(),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                child: Row(
                  children: [
                    Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(
                        color: palette.primarySoft,
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        Icons.person_outline_rounded,
                        size: 19,
                        color: palette.primary,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            translate('Not logged in'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: palette.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 1),
                          Text(
                            translate('Sign in to sync address book'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              color: palette.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    ElevatedButton(
                      onPressed: () => loginDialog(),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: palette.primary,
                        foregroundColor: Colors.white,
                        elevation: 0,
                        shadowColor: Colors.transparent,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 0),
                        minimumSize: const Size(0, 30),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(7),
                        ),
                      ),
                      child: Text(
                        translate('Login'),
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        }

        final displayName = gFFI.userModel.displayNameOrUserName;
        final resolvedAvatar =
            bind.mainResolveAvatarUrl(avatar: gFFI.userModel.avatar.value);
        final avatarWidget = buildAvatarWidget(
              avatar: resolvedAvatar,
              size: 34,
              fallback: _buildInitialAvatar(displayName, palette),
            ) ??
            _buildInitialAvatar(displayName, palette);
        final canOpenAccountSettings = !bind.isDisableSettings();

        return Container(
          decoration: BoxDecoration(
            color: palette.cardBg,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: palette.border, width: 1),
            boxShadow: palette.isDark
                ? null
                : [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.025),
                      blurRadius: 6,
                      offset: const Offset(0, 2),
                    ),
                  ],
          ),
          clipBehavior: Clip.antiAlias,
          child: Row(
            children: [
              Expanded(
                child: Material(
                  color: Colors.transparent,
                  child: InkWell(
                    onTap: canOpenAccountSettings
                        ? () => DesktopSettingPage.switch2page(
                            SettingsTabKey.account)
                        : null,
                    child: Tooltip(
                      message: canOpenAccountSettings
                          ? translate('Account')
                          : displayName,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(10, 9, 6, 9),
                        child: Row(
                          children: [
                            avatarWidget,
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    displayName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w600,
                                      color: palette.textPrimary,
                                    ),
                                  ),
                                  const SizedBox(height: 1),
                                  Text(
                                    '@$userName',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: palette.textSecondary,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: Material(
                  type: MaterialType.transparency,
                  child: Tooltip(
                    message: translate('Logout'),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: logOutConfirmDialog,
                      child: Padding(
                        padding: const EdgeInsets.all(6),
                        child: Icon(
                          Icons.logout_rounded,
                          size: 16,
                          color: palette.textSecondary,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      }),
    );
  }

  Widget _buildInitialAvatar(String name, _HomePalette palette) {
    final trimmed = name.trim();
    final initial =
        trimmed.isNotEmpty ? String.fromCharCode(trimmed.runes.first).toUpperCase() : '';
    return Container(
      width: 34,
      height: 34,
      decoration: BoxDecoration(
        color: palette.primarySoft,
        shape: BoxShape.circle,
      ),
      alignment: Alignment.center,
      child: initial.isNotEmpty
          ? Text(
              initial,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: palette.primary,
              ),
            )
          : Icon(
              Icons.person_rounded,
              size: 18,
              color: palette.primary,
            ),
    );
  }

  buildRightPane(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bgImage = getDiyBackgroundImage();
    final rightChild = Obx(() {
      final showSettings = DesktopHomePage.rightPaneSettingsOpen.value;
      return Stack(
        fit: StackFit.expand,
        children: [
          Offstage(
            offstage: showSettings,
            child: const ConnectionPage(),
          ),
          if (showSettings)
            DesktopSettingPage(
              key: const ValueKey('embedded-settings'),
              initialTabkey: DesktopHomePage.rightPaneSettingsTab.value,
              embedded: true,
              onClose: DesktopHomePage.closeInlineSettings,
            ),
        ],
      );
    });

    return Container(
      color: bgImage != null
          ? Colors.transparent
          : Theme.of(context).scaffoldBackgroundColor,
      child: bgImage != null
          ? buildGlassPane(
              child: rightChild,
              isDark: isDark,
              opacity: 0.7,
            )
          : rightChild,
    );
  }

  Widget buildMyDeviceCard(BuildContext context, _HomePalette palette) {
    return Consumer<ServerModel>(
      builder: (context, model, child) {
        final showOneTime = model.approveMode != 'click' &&
            model.verificationMethod != kUsePermanentPassword;
        final isIncomingOnly = bind.isIncomingOnly();

        void copyId() {
          Clipboard.setData(ClipboardData(text: model.serverId.text));
          showToast(translate("Copied"));
        }

        void copyPasswd() {
          if (showOneTime) {
            Clipboard.setData(ClipboardData(text: model.serverPasswd.text));
            showToast(translate("Copied"));
          }
        }

        return Container(
          margin: const EdgeInsets.fromLTRB(14, 10, 14, 0),
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
          decoration: BoxDecoration(
            color: palette.cardBg,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: palette.border, width: 1),
            boxShadow: palette.isDark
                ? null
                : [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.025),
                      blurRadius: 6,
                      offset: const Offset(0, 2),
                    ),
                  ],
          ),
          child: Material(
            type: MaterialType.transparency,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.computer_rounded,
                      size: 14,
                      color: palette.primary,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        translate("Your Desktop"),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: palette.textSecondary,
                        ),
                      ),
                    ),
                    Tooltip(
                      message: translate("desk_tip"),
                      child: Icon(
                        Icons.info_outline_rounded,
                        size: 14,
                        color: palette.textMuted,
                      ),
                    ),
                    if (isIncomingOnly && !bind.isDisableSettings()) ...[
                      const SizedBox(width: 4),
                      Tooltip(
                        message: translate('Settings'),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(6),
                          onTap: DesktopTabPage.onAddSetting,
                          child: Padding(
                            padding: const EdgeInsets.all(4),
                            child: Icon(
                              Icons.settings_outlined,
                              size: 16,
                              color: palette.textSecondary,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 8),
                Container(
                  height: 36,
                  padding: const EdgeInsets.only(left: 10, right: 4),
                  decoration: BoxDecoration(
                    color: palette.inputBg,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Expanded(
                        child: GestureDetector(
                          onDoubleTap: copyId,
                          child: TextFormField(
                            controller: model.serverId,
                            readOnly: true,
                            decoration: const InputDecoration(
                              border: InputBorder.none,
                              enabledBorder: InputBorder.none,
                              focusedBorder: InputBorder.none,
                              contentPadding: EdgeInsets.zero,
                              isDense: true,
                              filled: false,
                              fillColor: Colors.transparent,
                            ),
                            style: TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w700,
                              letterSpacing: 0.5,
                              color: palette.textPrimary,
                              fontFeatures: const [
                                FontFeature.tabularFigures()
                              ],
                            ),
                          ).workaroundFreezeLinuxMint(),
                        ),
                      ),
                      Tooltip(
                        message: translate('Copy'),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(6),
                          onTap: copyId,
                          child: Padding(
                            padding: const EdgeInsets.all(6),
                            child: Icon(
                              Icons.copy_rounded,
                              size: 15.5,
                              color: palette.textSecondary,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                AutoSizeText(
                  translate("One-time Password"),
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                    color: palette.textSecondary,
                  ),
                  maxLines: 1,
                ),
                const SizedBox(height: 5),
                Container(
                  height: 36,
                  padding: const EdgeInsets.only(left: 10, right: 4),
                  decoration: BoxDecoration(
                    color: palette.inputBg,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Expanded(
                        child: GestureDetector(
                          onDoubleTap: copyPasswd,
                          child: TextFormField(
                            controller: model.serverPasswd,
                            readOnly: true,
                            decoration: const InputDecoration(
                              border: InputBorder.none,
                              enabledBorder: InputBorder.none,
                              focusedBorder: InputBorder.none,
                              contentPadding: EdgeInsets.zero,
                              isDense: true,
                              filled: false,
                              fillColor: Colors.transparent,
                            ),
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              color: palette.textPrimary,
                              fontFeatures: const [
                                FontFeature.tabularFigures()
                              ],
                            ),
                          ).workaroundFreezeLinuxMint(),
                        ),
                      ),
                      if (showOneTime)
                        AnimatedRotationWidget(
                          onPressed: () => bind.mainUpdateTemporaryPassword(),
                          child: Tooltip(
                            message: translate('Refresh Password'),
                            child: Padding(
                              padding: const EdgeInsets.all(5),
                              child: RotatedBox(
                                quarterTurns: 2,
                                child: Icon(
                                  Icons.refresh_rounded,
                                  color: palette.textSecondary,
                                  size: 16,
                                ),
                              ),
                            ),
                          ),
                        ),
                      if (!bind.isDisableSettings())
                        Tooltip(
                          message: translate('Change Password'),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(6),
                            onTap: () => DesktopSettingPage.switch2page(
                                SettingsTabKey.safety),
                            child: Padding(
                              padding: const EdgeInsets.all(5),
                              child: Icon(
                                Icons.edit_outlined,
                                color: palette.textSecondary,
                                size: 15.5,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget buildOutgoingOnlyTip(BuildContext context, _HomePalette palette) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: Text(
        translate("outgoing_only_desk_tip"),
        overflow: TextOverflow.clip,
        style: TextStyle(
          fontSize: 12,
          height: 1.4,
          color: palette.textSecondary,
        ),
      ),
    );
  }

  Widget buildHelpCards(String updateUrl) {
    if (isWindows &&
        !bind.isDisableInstallation() &&
        bind.mainIsInstalled() &&
        !bind.isOutgoingOnly() &&
        !mainGetBoolOptionSync(kOptionStopService) &&
        !bind.mainIsInstalledDaemon(prompt: false)) {
      return buildInstallCard("", "install_daemon_tip", "Install", () async {
        await rustDeskWinManager.closeAllSubWindows();
        await start_service(true);
      });
    }
    if (!bind.isCustomClient() &&
        updateUrl.isNotEmpty &&
        !isCardClosed &&
        bind.mainUriPrefixSync().contains('rustdesk')) {
      final isToUpdate = (isWindows || isMacOS) && bind.mainIsInstalled();
      String btnText = isToUpdate ? 'Update' : 'Download';
      GestureTapCallback onPressed = () async {
        final Uri url = Uri.parse('https://rustdesk.com/download');
        await launchUrl(url);
      };
      if (isToUpdate) {
        onPressed = () {
          handleUpdate(updateUrl);
        };
      }
      return buildInstallCard(
          "Status",
          "${translate("new-version-of-{${bind.mainGetAppNameSync()}}-tip")} (${bind.mainGetNewVersion()}).",
          btnText,
          onPressed,
          closeButton: true,
          help: isToUpdate ? 'Changelog' : null,
          link: isToUpdate
              ? 'https://github.com/rustdesk/rustdesk/releases/tag/${bind.mainGetNewVersion()}'
              : null);
    }
    if (systemError.isNotEmpty) {
      return buildInstallCard("", systemError, "", () {});
    }

    if (isWindows && !bind.isDisableInstallation()) {
      if (!bind.mainIsInstalled()) {
        return buildInstallCard(
            "", bind.isOutgoingOnly() ? "" : "install_tip", "Install",
            () async {
          await rustDeskWinManager.closeAllSubWindows();
          bind.mainGotoInstall();
        });
      } else if (bind.mainIsInstalledLowerVersion()) {
        return buildInstallCard(
            "Status", "Your installation is lower version.", "Click to upgrade",
            () async {
          await rustDeskWinManager.closeAllSubWindows();
          bind.mainUpdateMe();
        });
      }
    } else if (isMacOS) {
      final isOutgoingOnly = bind.isOutgoingOnly();
      if (!(isOutgoingOnly || bind.mainIsCanScreenRecording(prompt: false))) {
        return buildInstallCard("Permissions", "config_screen", "Configure",
            () async {
          bind.mainIsCanScreenRecording(prompt: true);
          // macOS shows the request prompt only once per app, so later
          // presses would do nothing without opening the settings pane.
          launchUrl(Uri.parse(
              'x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture'));
          watchIsCanScreenRecording = true;
        }, help: 'Help', link: translate("doc_mac_permission"));
      } else if (!isOutgoingOnly && !bind.mainIsProcessTrusted(prompt: false)) {
        return buildInstallCard("Permissions", "config_acc", "Configure",
            () async {
          bind.mainIsProcessTrusted(prompt: true);
          watchIsProcessTrust = true;
        }, help: 'Help', link: translate("doc_mac_permission"));
      } else if (!bind.mainIsCanInputMonitoring(prompt: false)) {
        return buildInstallCard("Permissions", "config_input", "Configure",
            () async {
          bind.mainIsCanInputMonitoring(prompt: true);
          watchIsInputMonitoring = true;
        }, help: 'Help', link: translate("doc_mac_permission"));
      } else if (!isOutgoingOnly &&
          !svcStopped.value &&
          bind.mainIsInstalled() &&
          !bind.mainIsInstalledDaemon(prompt: false)) {
        return buildInstallCard("", "install_daemon_tip", "Install", () async {
          bind.mainIsInstalledDaemon(prompt: true);
        });
      }
      //// Disable microphone configuration for macOS. We will request the permission when needed.
      // else if ((await osxCanRecordAudio() !=
      //     PermissionAuthorizeType.authorized)) {
      //   return buildInstallCard("Permissions", "config_microphone", "Configure",
      //       () async {
      //     osxRequestAudio();
      //     watchIsCanRecordAudio = true;
      //   });
      // }
    } else if (isLinux) {
      if (bind.isOutgoingOnly()) {
        return Container();
      }
      final LinuxCards = <Widget>[];
      final drmSupported = bind.mainIsInstalled() &&
          bind.mainGetCommonSync(key: 'is-drm-capture-supported') == 'true';
      if (drmSupported && mainGetBoolOptionSync(kOptionAllowDrmCapture)) {
        // DRM capture reaches the session and the login screen: no warning.
      } else if (drmSupported &&
          !isOptionFixed(kOptionAllowDrmCapture) &&
          !bind.isDisableSettings()) {
        final currentIsWayland = bind.mainCurrentIsWayland();
        if (currentIsWayland || bind.mainIsLoginWayland()) {
          LinuxCards.add(buildInstallCard(
              "Warning",
              currentIsWayland ? "wayland-drm-tip" : "login-wayland-drm-tip",
              "Enable", () async {
            await mainSetBoolOption(kOptionAllowDrmCapture, true);
            setState(() {});
          },
              marginTop: LinuxCards.isEmpty ? 20.0 : 5.0,
              help: 'Help',
              link: currentIsWayland
                  ? 'https://rustdesk.com/docs/en/client/linux/#x11-required'
                  : 'https://rustdesk.com/docs/en/client/linux/#login-screen'));
        }
      } else if (bind.mainCurrentIsWayland()) {
        LinuxCards.add(buildInstallCard(
            "Warning", "wayland_experiment_tip", "", () async {},
            marginTop: LinuxCards.isEmpty ? 20.0 : 5.0,
            help: 'Help',
            link: 'https://rustdesk.com/docs/en/client/linux/#x11-required'));
      } else if (bind.mainIsLoginWayland()) {
        LinuxCards.add(buildInstallCard("Warning",
            "Login screen using Wayland is not supported", "", () async {},
            marginTop: LinuxCards.isEmpty ? 20.0 : 5.0,
            help: 'Help',
            link: 'https://rustdesk.com/docs/en/client/linux/#login-screen'));
      }
      if (LinuxCards.isNotEmpty) {
        return Column(
          children: LinuxCards,
        );
      }
    }
    if (bind.isIncomingOnly()) {
      final quitButtonText =
          bind.mainGetBuildinOption(key: kOptionQuitButtonText).trim();
      return Align(
        alignment: Alignment.centerRight,
        child: OutlinedButton(
          onPressed: () {
            SystemNavigator.pop(); // Close the application
            // https://github.com/flutter/flutter/issues/66631
            if (isWindows) {
              exit(0);
            }
          },
          child: Text(quitButtonText.isEmpty ? translate('Quit') : quitButtonText),
        ),
      ).marginAll(14);
    }
    return Container();
  }

  Widget buildInstallCard(String title, String content, String btnText,
      GestureTapCallback onPressed,
      {double marginTop = 20.0,
      String? help,
      String? link,
      bool? closeButton,
      String? closeOption}) {
    if (bind.mainGetBuildinOption(key: kOptionHideHelpCards) == 'Y' &&
        content != 'install_daemon_tip') {
      return const SizedBox();
    }
    void closeCard() async {
      if (closeOption != null) {
        await bind.mainSetLocalOption(key: closeOption, value: 'N');
        if (bind.mainGetLocalOption(key: closeOption) == 'N') {
          setState(() {
            isCardClosed = true;
          });
        }
      } else {
        setState(() {
          isCardClosed = true;
        });
      }
    }

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final primary =
        isDark ? const Color(0xFF4C9AFF) : const Color(0xFF2B7DE9);
    final cardBg = isDark
        ? const Color(0xFF242C3A)
        : const Color(0xFFF0F5FD);
    final cardBorder = isDark
        ? const Color(0xFF334155)
        : primary.withOpacity(0.22);
    final titleColor =
        isDark ? const Color(0xFFF3F4F6) : const Color(0xFF111827);
    final bodyColor =
        isDark ? const Color(0xFFCBD5E1) : const Color(0xFF475569);

    return Stack(
      children: [
        Container(
          margin: EdgeInsets.fromLTRB(
              14, marginTop == 20.0 ? 4 : marginTop, 14, 12),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: cardBg,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: cardBorder, width: 1),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.start,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (title.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(
                    translate(title),
                    style: TextStyle(
                      color: titleColor,
                      fontWeight: FontWeight.w600,
                      fontSize: 13,
                    ),
                  ),
                ),
              if (content.isNotEmpty)
                Padding(
                  padding: EdgeInsets.only(bottom: btnText.isNotEmpty ? 10 : 0),
                  child: Text(
                    translate(content),
                    style: TextStyle(
                      height: 1.45,
                      color: bodyColor,
                      fontWeight: FontWeight.normal,
                      fontSize: 12,
                    ),
                  ),
                ),
              if (btnText.isNotEmpty)
                SizedBox(
                  width: double.infinity,
                  height: 32,
                  child: OutlinedButton(
                    onPressed: onPressed,
                    style: OutlinedButton.styleFrom(
                      backgroundColor: isDark
                          ? primary.withOpacity(0.16)
                          : Colors.white,
                      foregroundColor: primary,
                      side: BorderSide(color: primary.withOpacity(0.45)),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                    ),
                    child: Text(
                      translate(btnText),
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: primary,
                      ),
                    ),
                  ),
                ),
              if (help != null)
                Center(
                  child: InkWell(
                    onTap: () async => await launchUrl(Uri.parse(link!)),
                    child: Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        translate(help),
                        style: TextStyle(
                          decoration: TextDecoration.underline,
                          color: primary,
                          fontSize: 11.5,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        if (closeButton == true)
          Positioned(
            top: 8,
            right: 16,
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: closeCard,
              child: Padding(
                padding: const EdgeInsets.all(4),
                child: Icon(
                  Icons.close_rounded,
                  color: bodyColor,
                  size: 16,
                ),
              ),
            ),
          ),
      ],
    );
  }

  @override
  void initState() {
    super.initState();
    _allPeersLoader.init((cb) {
      cb();
      if (mounted && _idFocusNode.hasFocus) {
        setState(() {});
      }
    });
    _idFocusNode.addListener(_onIdFocusChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final lastRemoteId = await bind.mainGetLastRemoteId();
      if (lastRemoteId != _idController.id && mounted) {
        setState(() {
          _idController.id = lastRemoteId;
          _idEditingController.text = _idController.text;
        });
      }
    });
    Get.put<TextEditingController>(_idEditingController);
    Get.put<IDTextEditingController>(_idController);
    _updateTimer = periodic_immediate(const Duration(seconds: 1), () async {
      await gFFI.serverModel.fetchID();
      final error = await bind.mainGetError();
      if (systemError != error) {
        systemError = error;
        setState(() {});
      }
      final v = await mainGetBoolOption(kOptionStopService);
      if (v != svcStopped.value) {
        svcStopped.value = v;
        setState(() {});
      }
      if (watchIsCanScreenRecording) {
        if (bind.mainIsCanScreenRecording(prompt: false)) {
          watchIsCanScreenRecording = false;
          setState(() {});
        }
      }
      if (watchIsProcessTrust) {
        if (bind.mainIsProcessTrusted(prompt: false)) {
          watchIsProcessTrust = false;
          setState(() {});
        }
      }
      if (watchIsInputMonitoring) {
        if (bind.mainIsCanInputMonitoring(prompt: false)) {
          watchIsInputMonitoring = false;
          // Do not notify for now.
          // Monitoring may not take effect until the process is restarted.
          // rustDeskWinManager.call(
          //     WindowType.RemoteDesktop, kWindowDisableGrabKeyboard, '');
          setState(() {});
        }
      }
      if (watchIsCanRecordAudio) {
        if (isMacOS) {
          Future.microtask(() async {
            if ((await osxCanRecordAudio() ==
                PermissionAuthorizeType.authorized)) {
              watchIsCanRecordAudio = false;
              setState(() {});
            }
          });
        } else {
          watchIsCanRecordAudio = false;
          setState(() {});
        }
      }
    });
    Get.put<RxBool>(svcStopped, tag: 'stop-service');
    rustDeskWinManager.registerActiveWindowListener(onActiveWindowChanged);

    screenToMap(window_size.Screen screen) => {
          'frame': {
            'l': screen.frame.left,
            't': screen.frame.top,
            'r': screen.frame.right,
            'b': screen.frame.bottom,
          },
          'visibleFrame': {
            'l': screen.visibleFrame.left,
            't': screen.visibleFrame.top,
            'r': screen.visibleFrame.right,
            'b': screen.visibleFrame.bottom,
          },
          'scaleFactor': screen.scaleFactor,
        };

    bool isChattyMethod(String methodName) {
      switch (methodName) {
        case kWindowBumpMouse: return true;
      }

      return false;
    }

    rustDeskWinManager.setMethodHandler((call, fromWindowId) async {
      if (!isChattyMethod(call.method)) {
        debugPrint(
          "[Main] call ${call.method} with args ${call.arguments} from window $fromWindowId");
      }
      if (call.method == kWindowMainWindowOnTop) {
        windowOnTop(null);
      } else if (call.method == kWindowRefreshCurrentUser) {
        gFFI.userModel.refreshCurrentUser();
      } else if (call.method == kWindowGetScreenList) {
        return jsonEncode(
            (await window_size.getScreenList()).map(screenToMap).toList());
      } else if (call.method == kWindowActionRebuild) {
        reloadCurrentWindow();
      } else if (call.method == kWindowEventShow) {
        await rustDeskWinManager.registerActiveWindow(call.arguments["id"]);
      } else if (call.method == kWindowEventHide) {
        await rustDeskWinManager.unregisterActiveWindow(call.arguments['id']);
      } else if (call.method == kWindowConnect) {
        await connectMainDesktop(
          call.arguments['id'],
          isFileTransfer: call.arguments['isFileTransfer'],
          isViewCamera: call.arguments['isViewCamera'],
          isTerminal: call.arguments['isTerminal'],
          isTcpTunneling: call.arguments['isTcpTunneling'],
          isRDP: call.arguments['isRDP'],
          password: call.arguments['password'],
          forceRelay: call.arguments['forceRelay'],
          connToken: call.arguments['connToken'],
          loginMethod: call.arguments['loginMethod'] ?? '',
        );
      } else if (call.method == kWindowBumpMouse) {
        return RdPlatformChannel.instance.bumpMouse(
          dx: call.arguments['dx'],
          dy: call.arguments['dy']);
      } else if (call.method == kWindowEventMoveTabToNewWindow) {
        final args = call.arguments.split(',');
        int? windowId;
        try {
          windowId = int.parse(args[0]);
        } catch (e) {
          debugPrint("Failed to parse window id '${call.arguments}': $e");
        }
        WindowType? windowType;
        try {
          windowType = WindowType.values.byName(args[3]);
        } catch (e) {
          debugPrint("Failed to parse window type '${call.arguments}': $e");
        }
        if (windowId != null && windowType != null) {
          await rustDeskWinManager.moveTabToNewWindow(
              windowId, args[1], args[2], windowType);
        }
      } else if (call.method == kWindowEventOpenMonitorSession) {
        final args = jsonDecode(call.arguments);
        final windowId = args['window_id'] as int;
        final peerId = args['peer_id'] as String;
        final display = args['display'] as int;
        final displayCount = args['display_count'] as int;
        final windowType = args['window_type'] as int;
        final screenRect = parseParamScreenRect(args);
        await rustDeskWinManager.openMonitorSession(
            windowId, peerId, display, displayCount, screenRect, windowType);
      } else if (call.method == kWindowEventRemoteWindowCoords) {
        final windowId = int.tryParse(call.arguments);
        if (windowId != null) {
          return jsonEncode(
              await rustDeskWinManager.getOtherRemoteWindowCoords(windowId));
        }
      }
    });
    _uniLinksSubscription = listenUniLinks();

    if (bind.isIncomingOnly()) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _updateWindowSize();
      });
    }
    WidgetsBinding.instance.addObserver(this);
  }

  _updateWindowSize() {
    RenderObject? renderObject = _childKey.currentContext?.findRenderObject();
    if (renderObject == null) {
      return;
    }
    if (renderObject is RenderBox) {
      final size = renderObject.size;
      if (size != imcomingOnlyHomeSize) {
        imcomingOnlyHomeSize = size;
        windowManager.setSize(getIncomingOnlyHomeSize());
      }
    }
  }

  @override
  void dispose() {
    _allPeersLoader.clear();
    _idFocusNode.removeListener(_onIdFocusChanged);
    _idController.dispose();
    _idEditingController.dispose();
    _idFocusNode.dispose();
    if (Get.isRegistered<IDTextEditingController>()) {
      Get.delete<IDTextEditingController>();
    }
    if (Get.isRegistered<TextEditingController>()) {
      Get.delete<TextEditingController>();
    }
    _uniLinksSubscription?.cancel();
    Get.delete<RxBool>(tag: 'stop-service');
    _updateTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state == AppLifecycleState.resumed) {
      shouldBeBlocked(_block, canBeBlocked);
    }
  }

  void onConnect(
      {bool isFileTransfer = false,
      bool isViewCamera = false,
      bool isTerminal = false,
      bool isTcpTunneling = false,
      bool isRDP = false}) {
    var id = _idController.id;
    connect(context, id,
        isFileTransfer: isFileTransfer,
        isViewCamera: isViewCamera,
        isTerminal: isTerminal,
        isTcpTunneling: isTcpTunneling,
        isRDP: isRDP);
  }

  Widget buildControlRemotePanel(BuildContext context, _HomePalette palette) {
    final showTerminal = !isTerminalMenuHidden();
    final showTcpTunneling = !isTcpTunnelingMenuHidden();
    final showViewCamera = !isViewCameraMenuHidden();
    final showRdp = isWindows && showTcpTunneling;

    Widget buildSecondaryButton({
      required IconData icon,
      required String label,
      String? tooltip,
      required VoidCallback onPressed,
    }) {
      return Tooltip(
        message: tooltip ?? label,
        child: SizedBox(
          height: 34,
          child: OutlinedButton(
            onPressed: onPressed,
            style: OutlinedButton.styleFrom(
              backgroundColor: palette.cardBg,
              foregroundColor: palette.textPrimary,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
              side: BorderSide(color: palette.border, width: 1),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
              ),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 15, color: palette.textSecondary),
                const SizedBox(width: 5),
                Flexible(
                  child: AutoSizeText(
                    label,
                    maxLines: 1,
                    minFontSize: 10,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: palette.textPrimary,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    PopupMenuItem<String> buildMoreMenuItem(
      String value,
      IconData icon,
      String label,
    ) {
      return PopupMenuItem<String>(
        value: value,
        height: 36,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 16, color: palette.textSecondary),
            const SizedBox(width: 8),
            Text(
              label,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
                color: palette.textPrimary,
              ),
            ),
          ],
        ),
      );
    }

    final moreMenuItems = <PopupMenuEntry<String>>[
      if (showTcpTunneling)
        buildMoreMenuItem(
          'tcp',
          Icons.swap_horiz_rounded,
          translate('TCP tunneling'),
        ),
      if (showViewCamera)
        buildMoreMenuItem(
          'camera',
          Icons.videocam_outlined,
          translate('View camera'),
        ),
      if (showRdp)
        buildMoreMenuItem(
          'rdp',
          Icons.cast_connected_rounded,
          'RDP',
        ),
    ];

    Widget buildMoreToolsButton() {
      return SizedBox(
        width: 34,
        height: 34,
        child: Material(
          color: palette.cardBg,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(8),
            side: BorderSide(color: palette.border, width: 1),
          ),
          clipBehavior: Clip.antiAlias,
          child: PopupMenuButton<String>(
            tooltip: translate('More'),
            padding: EdgeInsets.zero,
            offset: const Offset(0, 38),
            elevation: 6,
            color: palette.isDark ? const Color(0xFF222834) : Colors.white,
            surfaceTintColor: Colors.transparent,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
              side: BorderSide(color: palette.border, width: 1),
            ),
            itemBuilder: (_) => moreMenuItems,
            onSelected: (value) {
              switch (value) {
                case 'tcp':
                  onConnect(isTcpTunneling: true);
                  break;
                case 'camera':
                  onConnect(isViewCamera: true);
                  break;
                case 'rdp':
                  onConnect(isRDP: true);
                  break;
              }
            },
            child: Center(
              child: Icon(
                Icons.grid_view_rounded,
                size: 16,
                color: palette.textSecondary,
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      margin: const EdgeInsets.fromLTRB(14, 14, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            translate('Control Remote Desktop'),
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: palette.textPrimary,
            ),
          ),
          const SizedBox(height: 8),
          LayoutBuilder(
            builder: (context, constraints) => RawAutocomplete<Peer>(
              textEditingController: _idEditingController,
              focusNode: _idFocusNode,
              displayStringForOption: (peer) => formatID(peer.id),
              optionsBuilder: (TextEditingValue textEditingValue) {
                final query = textEditingValue.text.trim().toLowerCase();
                final queryCompact = trimID(query);
                final List<Peer> matches;
                if (query.isEmpty) {
                  matches = _allPeersLoader.peers.take(6).toList();
                } else {
                  matches = _allPeersLoader.peers.where((peer) {
                    if (peer.id.toLowerCase().contains(queryCompact)) {
                      return true;
                    }
                    if (peer.alias.toLowerCase().contains(query)) return true;
                    if (peer.hostname.toLowerCase().contains(query)) {
                      return true;
                    }
                    if (peer.username.toLowerCase().contains(query)) {
                      return true;
                    }
                    if (peer.note.toLowerCase().contains(query)) return true;
                    return false;
                  }).take(12).toList();
                }
                if (matches.isNotEmpty) {
                  _allPeersLoader.queryOnlines(matches);
                }
                return matches;
              },
              onSelected: (Peer peer) {
                _idController.id = peer.id;
                _idEditingController.text = formatID(peer.id);
                _idEditingController.selection = TextSelection.collapsed(
                  offset: _idEditingController.text.length,
                );
                onConnect();
              },
              fieldViewBuilder: (
                BuildContext context,
                TextEditingController fieldController,
                FocusNode fieldFocusNode,
                VoidCallback onFieldSubmitted,
              ) {
                return SizedBox(
                  height: 36,
                  child: TextField(
                    controller: fieldController,
                    focusNode: fieldFocusNode,
                    inputFormatters: [IDTextInputFormatter()],
                    textInputAction: TextInputAction.go,
                    onChanged: (v) {
                      _idController.id = v;
                    },
                    onSubmitted: (_) => onConnect(),
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w500,
                      color: palette.textPrimary,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                    decoration: InputDecoration(
                      hintText: translate('Enter Remote ID'),
                      hintStyle: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.normal,
                        color: palette.textMuted,
                      ),
                      filled: true,
                      fillColor: palette.inputBg,
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 8),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(8),
                        borderSide: BorderSide(color: palette.border, width: 1),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(8),
                        borderSide: BorderSide(color: palette.border, width: 1),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(8),
                        borderSide:
                            BorderSide(color: palette.primary, width: 1.5),
                      ),
                      suffixIconConstraints:
                          const BoxConstraints(minWidth: 32, minHeight: 32),
                      suffixIcon: ValueListenableBuilder<TextEditingValue>(
                        valueListenable: fieldController,
                        builder: (_, value, __) {
                          if (value.text.isEmpty) {
                            return const SizedBox.shrink();
                          }
                          return Material(
                            type: MaterialType.transparency,
                            child: Tooltip(
                              message: translate('Clear'),
                              child: InkWell(
                                borderRadius: BorderRadius.circular(12),
                                onTap: () {
                                  fieldController.clear();
                                  _idController.clear();
                                },
                                child: Padding(
                                  padding: const EdgeInsets.all(6),
                                  child: Icon(
                                    Icons.close_rounded,
                                    size: 15,
                                    color: palette.textMuted,
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ).workaroundFreezeLinuxMint(),
                );
              },
              optionsViewBuilder: (
                BuildContext context,
                AutocompleteOnSelected<Peer> onSelected,
                Iterable<Peer> options,
              ) {
                final optionList = options.toList(growable: false);
                return Align(
                  alignment: Alignment.topLeft,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Material(
                      elevation: palette.isDark ? 8 : 6,
                      shadowColor:
                          Colors.black.withOpacity(palette.isDark ? 0.45 : 0.14),
                      color: palette.cardBg,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                        side: BorderSide(color: palette.border, width: 1),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          maxHeight: 240,
                          maxWidth: constraints.maxWidth,
                          minWidth: constraints.maxWidth,
                        ),
                        child: ListView.builder(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          shrinkWrap: true,
                          itemCount: optionList.length,
                          itemBuilder: (context, index) {
                            final peer = optionList[index];
                            final highlighted =
                                AutocompleteHighlightedOption.of(context) ==
                                    index;
                            return AutocompletePeerTile(
                              peer: peer,
                              highlighted: highlighted,
                              onSelect: () => onSelected(peer),
                            );
                          },
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            height: 36,
            child: ElevatedButton.icon(
              onPressed: () => onConnect(),
              icon: const Icon(
                Icons.desktop_windows_rounded,
                size: 16,
                color: Colors.white,
              ),
              label: Text(
                translate('Connect'),
                style: const TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: palette.primary,
                foregroundColor: Colors.white,
                elevation: 0,
                shadowColor: Colors.transparent,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: buildSecondaryButton(
                  icon: Icons.folder_outlined,
                  label: translate('Transfer file'),
                  onPressed: () => onConnect(isFileTransfer: true),
                ),
              ),
              if (showTerminal) ...[
                const SizedBox(width: 6),
                Expanded(
                  child: buildSecondaryButton(
                    icon: Icons.terminal_rounded,
                    label: translate('Terminal'),
                    tooltip: '${translate('Terminal')} (Beta)',
                    onPressed: () => onConnect(isTerminal: true),
                  ),
                ),
              ],
              if (moreMenuItems.isNotEmpty) ...[
                const SizedBox(width: 6),
                buildMoreToolsButton(),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

void setPasswordDialog({VoidCallback? notEmptyCallback}) async {
  final p0 = TextEditingController(text: "");
  final p1 = TextEditingController(text: "");
  var errMsg0 = "";
  var errMsg1 = "";
  final localPasswordSet =
      (await bind.mainGetCommon(key: "local-permanent-password-set")) == "true";
  final permanentPasswordSet =
      (await bind.mainGetCommon(key: "permanent-password-set")) == "true";
  final presetPassword = permanentPasswordSet && !localPasswordSet;
  var canSubmit = false;
  final RxString rxPass = "".obs;
  final rules = [
    DigitValidationRule(),
    UppercaseValidationRule(),
    LowercaseValidationRule(),
    // SpecialCharacterValidationRule(),
    MinCharactersValidationRule(8),
  ];
  final maxLength = bind.mainMaxEncryptLen();
  final statusTip = localPasswordSet
      ? translate('password-hidden-tip')
      : (presetPassword ? translate('preset-password-in-use-tip') : '');
  final showStatusTipOnMobile =
      statusTip.isNotEmpty && !isDesktop && !isWebDesktop;

  gFFI.dialogManager.show((setState, close, context) {
    updateCanSubmit() {
      canSubmit = p0.text.trim().isNotEmpty || p1.text.trim().isNotEmpty;
    }

    submit() async {
      if (!canSubmit) {
        return;
      }
      setState(() {
        errMsg0 = "";
        errMsg1 = "";
      });
      final pass = p0.text.trim();
      if (pass.isNotEmpty) {
        final Iterable violations = rules.where((r) => !r.validate(pass));
        if (violations.isNotEmpty) {
          setState(() {
            errMsg0 =
                '${translate('Prompt')}: ${violations.map((r) => r.name).join(', ')}';
          });
          return;
        }
      }
      if (p1.text.trim() != pass) {
        setState(() {
          errMsg1 =
              '${translate('Prompt')}: ${translate("The confirmation is not identical.")}';
        });
        return;
      }
      final ok = await bind.mainSetPermanentPasswordWithResult(password: pass);
      if (!ok) {
        setState(() {
          errMsg0 = '${translate('Prompt')}: ${translate("Failed")}';
        });
        return;
      }
      if (pass.isNotEmpty) {
        notEmptyCallback?.call();
      }
      close();
    }

    return CustomAlertDialog(
      title: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.key, color: MyTheme.accent),
          Text(translate("Set Password")).paddingOnly(left: 10),
        ],
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 500),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              height: showStatusTipOnMobile ? 0.0 : 6.0,
            ),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    obscureText: true,
                    decoration: InputDecoration(
                        labelText: translate('Password'),
                        errorText: errMsg0.isNotEmpty ? errMsg0 : null),
                    controller: p0,
                    autofocus: true,
                    onChanged: (value) {
                      rxPass.value = value.trim();
                      setState(() {
                        errMsg0 = '';
                        updateCanSubmit();
                      });
                    },
                    maxLength: maxLength,
                  ).workaroundFreezeLinuxMint(),
                ),
              ],
            ),
            Row(
              children: [
                Expanded(child: PasswordStrengthIndicator(password: rxPass)),
              ],
            ).marginOnly(top: 2, bottom: showStatusTipOnMobile ? 2 : 8),
            SizedBox(
              height: showStatusTipOnMobile ? 0.0 : 8.0,
            ),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    obscureText: true,
                    decoration: InputDecoration(
                        labelText: translate('Confirmation'),
                        errorText: errMsg1.isNotEmpty ? errMsg1 : null),
                    controller: p1,
                    onChanged: (value) {
                      setState(() {
                        errMsg1 = '';
                        updateCanSubmit();
                      });
                    },
                    maxLength: maxLength,
                  ).workaroundFreezeLinuxMint(),
                ),
              ],
            ),
            if (statusTip.isNotEmpty)
              Row(
                children: [
                  Icon(Icons.info, color: Colors.amber, size: 18)
                      .marginOnly(right: 6),
                  Expanded(
                      child: Text(
                    statusTip,
                    style: const TextStyle(fontSize: 13, height: 1.1),
                  ))
                ],
              ).marginOnly(top: 6, bottom: 2),
            SizedBox(
              height: showStatusTipOnMobile ? 0.0 : 8.0,
            ),
            Obx(() {
              final isDark = Theme.of(context).brightness == Brightness.dark;
              return Wrap(
                runSpacing: showStatusTipOnMobile ? 4.0 : 6.0,
                spacing: 6,
                children: rules.map((e) {
                  final checked = e.validate(rxPass.value.trim());
                  final fg = checked
                      ? (isDark
                          ? const Color(0xFF34D399)
                          : const Color(0xFF059669))
                      : (isDark
                          ? const Color(0xFF9CA3AF)
                          : const Color(0xFF6B7280));
                  final bg = checked
                      ? const Color(0xFF10B981)
                          .withOpacity(isDark ? 0.16 : 0.10)
                      : (isDark
                          ? const Color(0xFF262D3B)
                          : const Color(0xFFF3F6FA));
                  final border = checked
                      ? const Color(0xFF10B981)
                          .withOpacity(isDark ? 0.35 : 0.25)
                      : (isDark
                          ? const Color(0xFF353E50)
                          : const Color(0xFFE2E8F0));
                  return Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: bg,
                      borderRadius: BorderRadius.circular(7),
                      border: Border.all(color: border, width: 1),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          checked
                              ? Icons.check_circle_rounded
                              : Icons.radio_button_unchecked_rounded,
                          size: 13.5,
                          color: fg,
                        ),
                        const SizedBox(width: 5),
                        Text(
                          e.name,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight:
                                checked ? FontWeight.w500 : FontWeight.w400,
                            color: fg,
                          ),
                        ),
                      ],
                    ),
                  );
                }).toList(),
              );
            })
          ],
        ),
      ),
      actions: (() {
        final cancelButton = dialogButton(
          "Cancel",
          icon: Icon(Icons.close_rounded),
          onPressed: close,
          isOutline: true,
        );
        final removeButton = dialogButton(
          "Remove",
          icon: Icon(Icons.delete_outline_rounded),
          onPressed: () async {
            setState(() {
              errMsg0 = "";
              errMsg1 = "";
            });
            final ok =
                await bind.mainSetPermanentPasswordWithResult(password: "");
            if (!ok) {
              setState(() {
                errMsg0 = '${translate('Prompt')}: ${translate("Failed")}';
              });
              return;
            }
            close();
          },
          buttonStyle: const ButtonStyle(
              backgroundColor: WidgetStatePropertyAll(Color(0xFFDC2626))),
        );
        final okButton = dialogButton(
          "OK",
          icon: Icon(Icons.done_rounded),
          onPressed: canSubmit ? submit : null,
        );
        if (!isDesktop && !isWebDesktop && localPasswordSet) {
          return [
            Align(
              alignment: Alignment.centerRight,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerRight,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    cancelButton,
                    const SizedBox(width: 4),
                    removeButton,
                    const SizedBox(width: 4),
                    okButton,
                  ],
                ),
              ),
            ),
          ];
        }
        return [
          cancelButton,
          if (localPasswordSet) removeButton,
          okButton,
        ];
      })(),
      onSubmit: canSubmit ? submit : null,
      onCancel: close,
    );
  });
}
