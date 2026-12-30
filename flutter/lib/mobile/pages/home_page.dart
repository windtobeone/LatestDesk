import 'dart:typed_data';

import 'package:auto_size_text/auto_size_text.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/common/widgets/autocomplete.dart';
import 'package:flutter_hbb/common/widgets/login.dart';
import 'package:flutter_hbb/common/widgets/peer_tab_page.dart';
import 'package:flutter_hbb/desktop/pages/desktop_setting_page.dart';
import 'package:flutter_hbb/mobile/pages/server_page.dart';
import 'package:flutter_hbb/mobile/pages/settings_page.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:get/get.dart';
import 'package:http/http.dart' as http;
import 'package:provider/provider.dart';
import '../../common.dart';
import '../../common/widgets/chat_page.dart';
import '../../models/platform_model.dart';
import '../../models/state_model.dart';
import 'connection_page.dart';

abstract class PageShape extends Widget {
  final String title = "";
  final Widget icon = Icon(null);
  final List<Widget> appBarActions = [];
}

class HomePage extends StatefulWidget {
  static final homeKey = GlobalKey<HomePageState>();

  HomePage() : super(key: homeKey);

  @override
  HomePageState createState() => HomePageState();
}

class HomePageState extends State<HomePage> {
  var _selectedIndex = 0;
  int get selectedIndex => _selectedIndex;
  final List<PageShape> _pages = [];
  int _chatPageTabIndex = -1;
  bool get isChatPageCurrentTab => isAndroid
      ? _selectedIndex == _chatPageTabIndex
      : false; // change this when ios have chat page

  void refreshPages() {
    setState(() {
      initPages();
    });
  }

  @override
  void initState() {
    super.initState();
    initPages();
  }

  void initPages() {
    _pages.clear();
    if (!bind.isIncomingOnly()) {
      _pages.add(ConnectionPage(
        appBarActions: [],
      ));
    }
    if (isAndroid && !bind.isOutgoingOnly()) {
      _chatPageTabIndex = _pages.length;
      _pages.addAll([ChatPage(type: ChatPageType.mobileMain), ServerPage()]);
    }
    _pages.add(SettingsPage());
  }

  @override
  Widget build(BuildContext context) {
    return WillPopScope(
        onWillPop: () async {
          if (_selectedIndex != 0) {
            setState(() {
              _selectedIndex = 0;
            });
          } else {
            return true;
          }
          return false;
        },
        child: Scaffold(
          // backgroundColor: MyTheme.grayBg,
          appBar: AppBar(
            centerTitle: true,
            title: appTitle(),
            actions: _pages.elementAt(_selectedIndex).appBarActions,
          ),
          bottomNavigationBar: BottomNavigationBar(
            key: navigationBarKey,
            items: _pages
                .map((page) =>
                    BottomNavigationBarItem(icon: page.icon, label: page.title))
                .toList(),
            currentIndex: _selectedIndex,
            type: BottomNavigationBarType.fixed,
            selectedItemColor: MyTheme.accent, //
            unselectedItemColor: MyTheme.darkGray,
            onTap: (index) => setState(() {
              // close chat overlay when go chat page
              if (_selectedIndex != index) {
                _selectedIndex = index;
                if (isChatPageCurrentTab) {
                  gFFI.chatModel.hideChatIconOverlay();
                  gFFI.chatModel.hideChatWindowOverlay();
                  gFFI.chatModel.mobileClearClientUnread(
                      gFFI.chatModel.currentKey.connId);
                }
              }
            }),
          ),
          body: _pages.elementAt(_selectedIndex),
        ));
  }

  Widget appTitle() {
    final currentUser = gFFI.chatModel.currentUser;
    final currentKey = gFFI.chatModel.currentKey;
    if (isChatPageCurrentTab &&
        currentUser != null &&
        currentKey.peerId.isNotEmpty) {
      final connected =
          gFFI.serverModel.clients.any((e) => e.id == currentKey.connId);
      return Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Tooltip(
            message: currentKey.isOut
                ? translate('Outgoing connection')
                : translate('Incoming connection'),
            child: Icon(
              currentKey.isOut
                  ? Icons.call_made_rounded
                  : Icons.call_received_rounded,
            ),
          ),
          Expanded(
            child: Center(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    "${currentUser.firstName}   ${currentUser.id}",
                  ),
                  if (connected)
                    Container(
                      width: 10,
                      height: 10,
                      decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: Color.fromARGB(255, 133, 246, 199)),
                    ).marginSymmetric(horizontal: 2),
                ],
              ),
            ),
          ),
        ],
      );
    }
    return Text(bind.mainGetAppNameSync());
  }
}

class _WebHomePalette {
  final bool isDark;

  const _WebHomePalette({required this.isDark});

  Color get primary =>
      isDark ? const Color(0xFF4C9AFF) : const Color(0xFF2B7DE9);
  Color get primarySoft => primary.withOpacity(isDark ? 0.16 : 0.10);
  Color get sidebarBg =>
      isDark ? const Color(0xFF1A1E26) : const Color(0xFFF7F9FC);
  Color get workspaceBg => isDark ? const Color(0xFF161A22) : Colors.white;
  Color get cardBg => isDark ? const Color(0xFF222834) : Colors.white;
  Color get inputBg =>
      isDark ? const Color(0xFF161A22) : const Color(0xFFF2F5FA);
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

class _WebBrandMark extends StatefulWidget {
  final double size;
  const _WebBrandMark({this.size = 24});

  @override
  State<_WebBrandMark> createState() => _WebBrandMarkState();
}

class _WebBrandMarkState extends State<_WebBrandMark> {
  static Uint8List? _cachedBytes;
  static bool _cachedIsSvg = false;
  static bool _fetched = false;

  @override
  void initState() {
    super.initState();
    if (!_fetched && isWeb) {
      _load();
    }
  }

  Future<void> _load() async {
    _fetched = true;
    try {
      final resp = await http.get(Uri.parse('/api/public/brand/favicon'));
      if (resp.statusCode == 200 && resp.bodyBytes.isNotEmpty) {
        final ct = (resp.headers['content-type'] ?? '').toLowerCase();
        final isSvg = ct.contains('svg') ||
            String.fromCharCodes(resp.bodyBytes.take(64))
                .trimLeft()
                .startsWith('<');
        _cachedBytes = resp.bodyBytes;
        _cachedIsSvg = isSvg;
        if (mounted) setState(() {});
      }
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final bytes = _cachedBytes;
    if (bytes != null && bytes.isNotEmpty) {
      if (_cachedIsSvg) {
        return SvgPicture.memory(
          bytes,
          width: widget.size,
          height: widget.size,
          fit: BoxFit.contain,
        );
      }
      return Image.memory(
        bytes,
        width: widget.size,
        height: widget.size,
        fit: BoxFit.contain,
        errorBuilder: (_, __, ___) => _fallback(),
      );
    }
    return _fallback();
  }

  Widget _fallback() {
    return Container(
      width: widget.size,
      height: widget.size,
      decoration: BoxDecoration(
        color: const Color(0xFF2B7DE9),
        borderRadius: BorderRadius.circular(6),
      ),
      alignment: Alignment.center,
      child: Icon(
        Icons.desktop_windows_rounded,
        size: widget.size * 0.62,
        color: Colors.white,
      ),
    );
  }
}

class WebHomePage extends StatefulWidget {
  const WebHomePage({Key? key}) : super(key: key);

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
  State<WebHomePage> createState() => _WebHomePageState();
}

class _WebHomePageState extends State<WebHomePage> {
  final _idController = IDTextEditingController();
  final _idEditingController = TextEditingController();
  final FocusNode _idFocusNode = FocusNode();
  final AllPeersLoader _allPeersLoader = AllPeersLoader();
  final _sidebarScrollController = ScrollController();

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
    if (!Get.isRegistered<IDTextEditingController>()) {
      Get.put<IDTextEditingController>(_idController);
    }
    if (!Get.isRegistered<TextEditingController>()) {
      Get.put<TextEditingController>(_idEditingController);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final lastRemoteId = await bind.mainGetLastRemoteId();
      if (lastRemoteId.isNotEmpty && lastRemoteId != _idController.id && mounted) {
        setState(() {
          _idController.id = lastRemoteId;
          _idEditingController.text = _idController.text;
        });
      }
      if (mounted) {
        handleUnilink(context);
      }
    });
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

  @override
  void dispose() {
    _allPeersLoader.clear();
    _idFocusNode.removeListener(_onIdFocusChanged);
    _idController.dispose();
    _idEditingController.dispose();
    _idFocusNode.dispose();
    _sidebarScrollController.dispose();
    if (Get.isRegistered<IDTextEditingController>()) {
      Get.delete<IDTextEditingController>();
    }
    if (Get.isRegistered<TextEditingController>()) {
      Get.delete<TextEditingController>();
    }
    super.dispose();
  }

  void _onConnect({
    bool isFileTransfer = false,
    bool isTerminal = false,
  }) {
    final id = _idController.id;
    if (id.isEmpty) return;
    connect(
      context,
      id,
      isFileTransfer: isFileTransfer,
      isTerminal: isTerminal,
    );
  }

  @override
  Widget build(BuildContext context) {
    stateGlobal.isInMainPage = true;
    Provider.of<FfiModel>(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final palette = _WebHomePalette(isDark: isDark);

    return Scaffold(
      backgroundColor: palette.workspaceBg,
      body: LayoutBuilder(
        builder: (context, constraints) {
          final isWide = constraints.maxWidth >= 760;
          if (!isWide) {
            return _buildNarrowLayout(context, palette);
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildLeftSidebar(context, palette),
              VerticalDivider(width: 1, thickness: 1, color: palette.divider),
              Expanded(child: _buildRightWorkspace(context, palette)),
            ],
          );
        },
      ),
    );
  }

  Widget _buildLeftSidebar(BuildContext context, _WebHomePalette palette) {
    final appName = bind.mainGetAppNameSync().trim();
    final brandTitle = appName.isNotEmpty ? appName : 'RustDesk';

    return Container(
      width: 276,
      color: palette.sidebarBg,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 14, 4),
            child: Row(
              children: [
                const _WebBrandMark(size: 24),
                const SizedBox(width: 9),
                Expanded(
                  child: Text(
                    brandTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 15.5,
                      fontWeight: FontWeight.w700,
                      color: palette.textPrimary,
                      letterSpacing: -0.2,
                    ),
                  ),
                ),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: palette.primarySoft,
                    borderRadius: BorderRadius.circular(5),
                  ),
                  child: Text(
                    'Web',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: palette.primary,
                    ),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: SingleChildScrollView(
              controller: _sidebarScrollController,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!bind.isDisableAccount())
                    _buildAccountCard(context, palette),
                  _buildControlRemotePanel(context, palette),
                ],
              ),
            ),
          ),
          _buildBottomStatusBar(context, palette),
        ],
      ),
    );
  }

  Widget _buildRightWorkspace(BuildContext context, _WebHomePalette palette) {
    return Container(
      color: palette.workspaceBg,
      child: Obx(() {
        final showSettings = WebHomePage.rightPaneSettingsOpen.value;
        final tabKey = WebHomePage.rightPaneSettingsTab.value;
        return Stack(
          fit: StackFit.expand,
          children: [
            Offstage(
              offstage: showSettings,
              child: const Padding(
                padding: EdgeInsets.fromLTRB(20, 14, 8, 8),
                child: PeerTabPage(),
              ),
            ),
            if (showSettings)
              DesktopSettingPage(
                key: const ValueKey('web-embedded-settings'),
                initialTabkey: tabKey,
                isEmbedded: true,
                onClose: WebHomePage.closeInlineSettings,
              ),
          ],
        );
      }),
    );
  }

  Widget _buildNarrowLayout(BuildContext context, _WebHomePalette palette) {
    final appName = bind.mainGetAppNameSync().trim();
    final brandTitle = appName.isNotEmpty ? appName : 'RustDesk';

    return Column(
      children: [
        Container(
          height: 52,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            color: palette.sidebarBg,
            border: Border(bottom: BorderSide(color: palette.divider, width: 1)),
          ),
          child: Row(
            children: [
              const _WebBrandMark(size: 22),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  brandTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: palette.textPrimary,
                  ),
                ),
              ),
              if (!bind.isDisableAccount())
                Obx(() {
                  final loggedIn = gFFI.userModel.userName.value.isNotEmpty;
                  return Tooltip(
                    message:
                        loggedIn ? translate('Account') : translate('Login'),
                    child: IconButton(
                      icon: Icon(
                        loggedIn
                            ? Icons.account_circle_rounded
                            : Icons.login_rounded,
                        size: 20,
                        color: loggedIn ? palette.primary : palette.textSecondary,
                      ),
                      onPressed: () {
                        if (loggedIn) {
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) => DesktopSettingPage(
                                initialTabkey: SettingsTabKey.account,
                              ),
                            ),
                          );
                        } else {
                          loginDialog();
                        }
                      },
                    ),
                  );
                }),
              if (!bind.isDisableSettings())
                Tooltip(
                  message: translate('Settings'),
                  child: IconButton(
                    icon: Icon(
                      Icons.settings_outlined,
                      size: 20,
                      color: palette.textSecondary,
                    ),
                    onPressed: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => DesktopSettingPage(
                            initialTabkey: SettingsTabKey.general,
                          ),
                        ),
                      );
                    },
                  ),
                ),
            ],
          ),
        ),
        _buildControlRemotePanel(context, palette, compact: true),
        Divider(height: 1, thickness: 1, color: palette.divider),
        const Expanded(
          child: Padding(
            padding: EdgeInsets.fromLTRB(12, 10, 12, 6),
            child: PeerTabPage(),
          ),
        ),
      ],
    );
  }

  Widget _buildAccountCard(BuildContext context, _WebHomePalette palette) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 0),
      child: Obx(() {
        final userName = gFFI.userModel.userName.value;
        final isLoggedIn = userName.isNotEmpty;
        if (!isLoggedIn) {
          return Material(
            color: palette.isDark
                ? palette.primary.withOpacity(0.10)
                : palette.primary.withOpacity(0.05),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
              side: BorderSide(
                color:
                    palette.primary.withOpacity(palette.isDark ? 0.35 : 0.25),
                width: 1,
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () => loginDialog(),
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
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
                        ? () => WebHomePage.openInlineSettings(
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

  Widget _buildInitialAvatar(String name, _WebHomePalette palette) {
    final trimmed = name.trim();
    final initial = trimmed.isNotEmpty
        ? String.fromCharCode(trimmed.runes.first).toUpperCase()
        : '';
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

  Widget _buildControlRemotePanel(
    BuildContext context,
    _WebHomePalette palette, {
    bool compact = false,
  }) {
    Widget buildSecondaryButton({
      required IconData icon,
      required String label,
      required VoidCallback onPressed,
    }) {
      return Tooltip(
        message: label,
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

    return Container(
      margin: compact
          ? const EdgeInsets.fromLTRB(12, 10, 12, 10)
          : const EdgeInsets.fromLTRB(14, 16, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!compact) ...[
            Text(
              translate('Control Remote Desktop'),
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: palette.textPrimary,
              ),
            ),
            const SizedBox(height: 8),
          ],
          LayoutBuilder(
            builder: (context, constraints) => RawAutocomplete<Peer>(
              textEditingController: _idEditingController,
              focusNode: _idFocusNode,
              displayStringForOption: (peer) => formatID(peer.id),
              optionsBuilder: (TextEditingValue textEditingValue) {
                final query = textEditingValue.text.trim().toLowerCase();
                final queryCompact = trimID(query);
                if (query.isEmpty) {
                  return _allPeersLoader.peers.take(6).toList();
                }
                return _allPeersLoader.peers.where((peer) {
                  if (peer.id.toLowerCase().contains(queryCompact)) return true;
                  if (peer.alias.toLowerCase().contains(query)) return true;
                  if (peer.hostname.toLowerCase().contains(query)) return true;
                  if (peer.username.toLowerCase().contains(query)) return true;
                  if (peer.note.toLowerCase().contains(query)) return true;
                  return false;
                }).take(12).toList();
              },
              onSelected: (Peer peer) {
                _idController.id = peer.id;
                _idEditingController.text = formatID(peer.id);
                _idEditingController.selection = TextSelection.collapsed(
                  offset: _idEditingController.text.length,
                );
                _onConnect();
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
                    onChanged: (v) => _idController.id = v,
                    onSubmitted: (_) => _onConnect(),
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
                  ),
                );
              },
              optionsViewBuilder: (
                BuildContext context,
                AutocompleteOnSelected<Peer> onSelected,
                Iterable<Peer> options,
              ) {
                final optionList = options.toList(growable: false);
                if (optionList.isEmpty) return const SizedBox.shrink();
                return Align(
                  alignment: Alignment.topLeft,
                  child: Material(
                    elevation: 8,
                    color: palette.cardBg,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                      side: BorderSide(color: palette.border, width: 1),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: 260,
                        maxWidth: constraints.maxWidth,
                      ),
                      child: ListView.builder(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        shrinkWrap: true,
                        itemCount: optionList.length,
                        itemBuilder: (context, index) {
                          final peer = optionList[index];
                          return AutocompletePeerTile(
                            peer: peer,
                            onSelect: () => onSelected(peer),
                          );
                        },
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
              onPressed: () => _onConnect(),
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
                  onPressed: () => _onConnect(isFileTransfer: true),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: buildSecondaryButton(
                  icon: Icons.terminal_rounded,
                  label: translate('Terminal'),
                  onPressed: () => _onConnect(isTerminal: true),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildBottomStatusBar(BuildContext context, _WebHomePalette palette) {
    return Container(
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: palette.divider, width: 1)),
      ),
      child: Row(
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: const BoxDecoration(
              color: Color(0xFF16A34A),
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              translate('Ready'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12.5,
                color: palette.textSecondary,
              ),
            ),
          ),
          if (!bind.isDisableSettings())
            Obx(() {
              final active = WebHomePage.rightPaneSettingsOpen.value;
              return Tooltip(
                message: active ? translate('Close') : translate('Settings'),
                child: Material(
                  type: MaterialType.transparency,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(6),
                    onTap: WebHomePage.toggleInlineSettings,
                    child: Container(
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(
                        color:
                            active ? palette.primarySoft : Colors.transparent,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Icon(
                        active ? Icons.settings : Icons.settings_outlined,
                        size: 17,
                        color: active ? palette.primary : palette.textSecondary,
                      ),
                    ),
                  ),
                ),
              );
            }),
        ],
      ),
    );
  }

  void handleUnilink(BuildContext context) {
    if (webInitialLink.isEmpty) {
      return;
    }
    final link = webInitialLink;
    webInitialLink = '';
    final splitter = ["/#/", "/#", "#/", "#"];
    var fakelink = '';
    for (var s in splitter) {
      if (link.contains(s)) {
        var list = link.split(s);
        if (list.length < 2 || list[1].isEmpty) {
          return;
        }
        list.removeAt(0);
        fakelink = "rustdesk://${list.join(s)}";
        break;
      }
    }
    if (fakelink.isEmpty) {
      return;
    }
    final uri = Uri.tryParse(fakelink);
    if (uri == null) {
      return;
    }
    final args = urlLinkToCmdArgs(uri);
    if (args == null || args.isEmpty) {
      return;
    }
    bool isFileTransfer = false;
    bool isViewCamera = false;
    bool isTerminal = false;
    String? id;
    String? password;
    for (int i = 0; i < args.length; i++) {
      switch (args[i]) {
        case '--connect':
        case '--play':
          id = args[i + 1];
          i++;
          break;
        case '--file-transfer':
          isFileTransfer = true;
          id = args[i + 1];
          i++;
          break;
        case '--view-camera':
          isViewCamera = true;
          id = args[i + 1];
          i++;
          break;
        case '--terminal':
          isTerminal = true;
          id = args[i + 1];
          i++;
          break;
        case '--terminal-admin':
          setEnvTerminalAdmin();
          isTerminal = true;
          id = args[i + 1];
          i++;
          break;
        case '--password':
          password = args[i + 1];
          i++;
          break;
        default:
          break;
      }
    }
    if (id != null) {
      connect(
        context,
        id,
        isFileTransfer: isFileTransfer,
        isViewCamera: isViewCamera,
        isTerminal: isTerminal,
        password: password,
      );
    }
  }
}
