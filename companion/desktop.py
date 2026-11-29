"""NearTransfer Windows desktop. Native widgets, persistent local HTTPS service."""
from __future__ import annotations
import argparse
from concurrent.futures import ThreadPoolExecutor
import ctypes
import hashlib
import json
import logging
import os
from pathlib import Path
import sys
import time
from PySide6.QtCore import QObject, QPointF, QRectF, QSignalBlocker, QSize, Qt, QTimer, QUrl, Signal
from PySide6.QtGui import QAction, QColor, QDesktopServices, QFont, QIcon, QPainter, QPen, QPixmap
from PySide6.QtNetwork import QLocalServer, QLocalSocket
from PySide6.QtWidgets import (QApplication, QCheckBox, QComboBox, QDialog, QFileDialog,
    QFrame, QGridLayout, QHBoxLayout, QLabel, QLineEdit, QListWidget, QMainWindow, QMenu,
    QMessageBox, QPlainTextEdit, QProgressBar, QPushButton, QScrollArea, QStackedWidget,
    QSystemTrayIcon, QVBoxLayout, QWidget)
from desktop_runtime import DesktopRuntime, default_data_root
from media import create_thumbnail
from desktop_widgets import TransferTile, RecordDialog, DeviceCard, preview_file
from taskbar_attention import TaskbarAttention
import shell_integration

STYLE = '''
QWidget { font-family: "Microsoft YaHei UI", "Segoe UI"; font-size: 13px; color: #22334b; }
QMainWindow, QDialog { background: #f4f7fb; }
QWidget#sidebar { background: #eaf0f8; border-right: 1px solid #dae4f0; }
QLabel#brand { font-size: 27px; font-weight: 700; color: #183c70; }
QLabel#eyebrow { font-size: 11px; color: #6b82a4; letter-spacing: 3px; }
QLabel#title { font-size: 30px; font-weight: 700; color: #18324f; }
QLabel#section { font-size: 16px; font-weight: 600; }
QLabel#muted { color: #71819a; }
QLabel#notice { color: #2e5c93; background: #e9f2ff; border-radius: 12px; padding: 12px; }
QLabel#status { color: #3d7567; background: #e7f3ee; border-radius: 14px; padding: 7px 12px; }
QFrame#card { background: white; border: 1px solid #e1e8f2; border-radius: 18px; }
QPushButton { background: #ffffff; border: 1px solid #dce5f0; border-radius: 10px; padding: 10px 16px; }
QPushButton:hover { background: #edf4ff; border-color: #b7ceef; }
QPushButton:pressed { background: #dbeaff; }
QPushButton:disabled { color: #9aabc0; background: #f0f3f8; border-color: #e6ebf2; }
QPushButton#primary { background: #2468db; color: white; border: 1px solid #2468db; font-weight: 600; }
QPushButton#primary:hover { background: #1a59c0; }
QPushButton#primary:disabled { background: #9db9e6; border-color: #9db9e6; color: white; }
QPushButton#nav { text-align: left; background: transparent; border: none; padding: 13px 18px; }
QPushButton#nav:checked { background: white; color: #2468db; font-weight: 600; }
QLineEdit, QComboBox, QPlainTextEdit { background: white; border: 1px solid #dce5f0; border-radius: 9px; padding: 10px; selection-background-color: #2468db; }
QComboBox::drop-down { border: none; width: 24px; }
QListWidget { background: transparent; border: none; outline: none; }
QListWidget::item { background: white; border: 1px solid #e1e8f2; border-radius: 12px; padding: 14px; margin-bottom: 8px; }
QListWidget::item:selected { background: #edf4ff; color: #2468db; border-color: #adc8ee; }
QScrollArea { background: transparent; border: none; }
QWidget#scrollContent { background: transparent; }
QProgressBar { background: #eaf0f7; border: none; border-radius: 3px; min-height: 6px; max-height: 6px; }
QProgressBar::chunk { background: #4381e5; border-radius: 3px; }
QCheckBox { spacing: 9px; padding: 6px 0; }
QCheckBox::indicator { width: 18px; height: 18px; }
QFrame#fileCard { background: white; border: 1px solid #e0e7ef; border-radius: 15px; }
QFrame#fileCard:hover { border-color: #a6c3e8; background: #fbfdff; }
QLabel#fileIcon { background: #edf3fb; border-radius: 12px; color: #366faa; font-size: 24px; }
QLabel#fileName { font-size: 14px; font-weight: 600; color: #203953; }
QLabel#percent { color: #2468db; font-weight: 600; min-width: 45px; }
QFrame#dropZone { background: #f2f7ff; border: 1px dashed #9bbce6; border-radius: 18px; }
QToolTip { background: white; color: #22334b; border: 1px solid #cedced; padding: 6px; }
QFrame#deviceCard { background: transparent; }
QPushButton#deviceName { background: transparent; border: none; padding: 3px 0; font-size: 15px; }
QPushButton#removeDevice { color: #ef4c53; border: none; background: transparent; padding: 4px; font-size: 12px; }
QPushButton#removeDevice:hover { background: #fff0f1; border-radius: 10px; }
QLabel#floatingNotice { background: rgba(251,253,255,245); color: #284b72; border: 1px solid #cbdced; border-radius: 19px; padding: 18px 22px; font-size: 14px; }
'''


def label(text, kind=None, wrap=False):
    result = QLabel(text)
    result.setTextFormat(Qt.TextFormat.PlainText)
    if kind:
        result.setObjectName(kind)
    result.setWordWrap(wrap)
    return result


def button(text, callback, primary=False):
    result = QPushButton(text)
    result.setCursor(Qt.CursorShape.PointingHandCursor)
    if primary:
        result.setObjectName('primary')
    result.clicked.connect(callback)
    return result


def card():
    widget = QFrame()
    widget.setObjectName('card')
    layout = QVBoxLayout(widget)
    layout.setContentsMargins(22, 20, 22, 20)
    layout.setSpacing(14)
    return widget, layout


def size_text(size):
    for unit in ('B', 'KB', 'MB', 'GB', 'TB'):
        if size < 1024 or unit == 'TB':
            return f'{size:.1f} {unit}' if unit != 'B' else f'{size} B'
        size /= 1024


def app_icon():
    asset = Path(__file__).parent / 'assets' / 'app.png'
    if asset.exists():
        return QIcon(str(asset))
    pixmap = QPixmap(128, 128)
    pixmap.fill(Qt.GlobalColor.transparent)
    painter = QPainter(pixmap)
    painter.setRenderHint(QPainter.RenderHint.Antialiasing)
    painter.setPen(Qt.PenStyle.NoPen)
    painter.setBrush(QColor('#2468db'))
    painter.drawRoundedRect(QRectF(4, 4, 120, 120), 28, 28)
    painter.setPen(QPen(QColor('white'), 5))
    for radius in (17, 31, 45):
        painter.drawEllipse(QPointF(64, 64), radius, radius)
    painter.end()
    return QIcon(pixmap)


class Radar(QWidget):
    def __init__(self):
        super().__init__()
        self.setFixedSize(160, 125)
        self.setAccessibleName('局域网直连')

    def paintEvent(self, event):
        painter = QPainter(self)
        painter.setRenderHint(QPainter.RenderHint.Antialiasing)
        for radius in (27, 43, 58):
            painter.setPen(QPen(QColor('#d3e2f7'), 1))
            painter.setBrush(Qt.BrushStyle.NoBrush)
            painter.drawEllipse(QPointF(80, 62), radius, radius)
        painter.setBrush(QColor('#edf4ff'))
        painter.setPen(QPen(QColor('#77a5e7'), 1.5))
        painter.drawRoundedRect(QRectF(64, 34, 32, 56), 7, 7)
        painter.setPen(QPen(QColor('#2468db'), 2))
        painter.drawLine(75, 82, 85, 82)
        painter.setBrush(QColor('#2468db')); painter.setPen(Qt.PenStyle.NoPen)
        painter.drawEllipse(QPointF(130, 28), 5, 5)
        painter.end()


class DropZone(QFrame):
    files = Signal(list)
    def __init__(self, chooser):
        super().__init__()
        self.setObjectName('dropZone'); self.setAcceptDrops(True)
        layout = QVBoxLayout(self)
        layout.setContentsMargins(24, 22, 24, 22)
        layout.setSpacing(9)
        title = label('把文件放在这里', 'section')
        title.setAlignment(Qt.AlignmentFlag.AlignCenter)
        subtitle = label('照片、视频、文件 · 保留原始画质', 'muted')
        subtitle.setAlignment(Qt.AlignmentFlag.AlignCenter)
        layout.addWidget(title); layout.addWidget(subtitle)
        self.choose = button('选择文件', chooser, True)
        self.choose.setFixedWidth(150)
        layout.addWidget(self.choose, alignment=Qt.AlignmentFlag.AlignCenter)

    def dragEnterEvent(self, event):
        if event.mimeData().hasUrls() and all(url.isLocalFile() for url in event.mimeData().urls()):
            event.acceptProposedAction()

    def dropEvent(self, event):
        self.files.emit([url.toLocalFile() for url in event.mimeData().urls() if url.isLocalFile()])
        event.acceptProposedAction()


class Events(QObject):
    snapshot = Signal(dict)
    sent = Signal(int, str)
    error = Signal(str)
    thumbnail_ready = Signal(str)
    preview_ready = Signal(dict, str)
    queued = Signal(str)
    clipboard_queued = Signal(bool, str)


class PairDialog(QDialog):
    def __init__(self, parent, pending):
        super().__init__(parent)
        self.setWindowTitle('确认配对 · 近传')
        self.setMinimumWidth(430)
        self.request_id = pending['id']
        self.decided = False
        layout = QVBoxLayout(self); layout.setContentsMargins(32, 28, 32, 28); layout.setSpacing(20)
        layout.addWidget(label(pending['name'] + ' 请求连接', 'section', True))
        layout.addWidget(label('请核对手机上显示的六位数字。', 'muted'))
        code = label(pending['code'])
        code.setStyleSheet('font: 600 42px "Consolas"; color: #2468db; padding: 18px; background: #eaf2ff; border-radius: 16px;')
        code.setAlignment(Qt.AlignmentFlag.AlignCenter); code.setAccessibleName('配对数字 ' + pending['code'])
        layout.addWidget(code)
        layout.addWidget(label('数字相同再确认。配对后，下次会自动连接。', 'muted', True))
        row = QHBoxLayout()
        row.addWidget(button('拒绝', self.reject))
        self.approve = button('数字相同，确认配对', self.accept, True)
        row.addWidget(self.approve); layout.addLayout(row)
        self.setModal(False)


class MainWindow(QMainWindow):
    def __init__(self, runtime, icon):
        super().__init__()
        self.runtime, self.icon = runtime, icon
        self.setWindowTitle('近传 · NearTransfer')
        self.setWindowIcon(icon); self.resize(1120, 850); self.setMinimumSize(960, 720)
        self.pool = ThreadPoolExecutor(max_workers=3, thread_name_prefix='neartransfer-desktop')
        self.events = Events(); self.events.snapshot.connect(self.apply_snapshot)
        self.events.sent.connect(self.sent); self.events.error.connect(self.error)
        self.snapshot_pending = False; self.busy = False; self.quitting = False
        self.current = {}; self.device_signature = None; self.history_signature = None
        self.dialogs = {}; self.handled = set(); self.seen_completed = None
        self.last_wire_sample = None
        self.staged_files = []; self.staged_targets = {}; self.preparing_files = set()
        self.thumbnail_jobs = set(); self.record_widgets = {}; self.recent_widgets = {}
        self.events.thumbnail_ready.connect(self.thumbnail_ready)
        self.events.preview_ready.connect(self.show_record)
        self.events.queued.connect(self.unstage_file)
        self.events.clipboard_queued.connect(self.clipboard_queued)
        self.clipboard_busy = False
        base = QWidget(); self.setCentralWidget(base)
        root = QHBoxLayout(base); root.setContentsMargins(0, 0, 0, 0); root.setSpacing(0)
        sidebar = QWidget(); sidebar.setObjectName('sidebar'); sidebar.setFixedWidth(184)
        side = QVBoxLayout(sidebar); side.setContentsMargins(18, 30, 18, 24); side.setSpacing(8)
        logo = QLabel(); logo.setPixmap(icon.pixmap(44, 44)); side.addWidget(logo)
        side.addWidget(label('近传', 'brand')); side.addWidget(label('NEARTRANSFER', 'eyebrow')); side.addSpacing(32)
        self.nav = []
        self.pages = QStackedWidget()
        for index, name in enumerate(('传送', '传输记录', '设置')):
            item = button(name, lambda checked=False, i=index: self.navigate(i))
            item.setObjectName('nav'); item.setCheckable(True); self.nav.append(item); side.addWidget(item)
        side.addStretch(); side.addWidget(label('文件，就在你身边。', 'muted', True))
        side.addWidget(label('0.7.3.1  ·  Windows', 'eyebrow'))
        content = QWidget(); content_layout = QVBoxLayout(content); content_layout.setContentsMargins(0, 0, 0, 0)
        self.banner_host = content
        self.clipboard_banner = QLabel(content); self.clipboard_banner.setObjectName('floatingNotice')
        self.clipboard_banner.setTextFormat(Qt.TextFormat.PlainText); self.clipboard_banner.setWordWrap(True); self.clipboard_banner.setVisible(False)
        self.clipboard_banner.setAccessibleName('剪贴板通知')
        content_layout.addWidget(self.pages, 1)
        self.attention = TaskbarAttention(self)
        self.banner_timer = QTimer(self); self.banner_timer.setSingleShot(True)
        self.banner_timer.timeout.connect(self.clipboard_banner.hide)
        root.addWidget(sidebar); root.addWidget(content, 1)
        self.home(); self.history(); self.settings()
        self.navigate(0)
        self.tray = QSystemTrayIcon(icon, self)
        self.tray.setToolTip('近传 · 局域网传输')
        menu = QMenu()
        menu.addAction('打开近传', self.reveal)
        menu.addAction('打开接收文件夹', self.open_received)
        menu.addSeparator(); menu.addAction('退出近传', self.quit_app)
        self.tray.setContextMenu(menu)
        self.tray.activated.connect(lambda reason: self.reveal() if reason in (QSystemTrayIcon.ActivationReason.Trigger, QSystemTrayIcon.ActivationReason.DoubleClick) else None)
        self.tray.show()
        self.timer = QTimer(self); self.timer.timeout.connect(self.poll); self.timer.start(1000)
        self.poll()

    def page(self, title, subtitle):
        page = QWidget(); layout = QVBoxLayout(page)
        layout.setContentsMargins(32, 28, 32, 26); layout.setSpacing(18)
        layout.addWidget(label(title, 'title')); layout.addWidget(label(subtitle, 'muted', True))
        self.pages.addWidget(page)
        return layout

    def home(self):
        outer = self.page('文件，轻松到身边。', '同一局域网自动发现 · 原文件传送 · 中断后继续')
        home_scroll = QScrollArea(); home_scroll.setWidgetResizable(True)
        home_content = QWidget(); home_content.setObjectName('scrollContent')
        layout = QVBoxLayout(home_content); layout.setContentsMargins(0, 0, 0, 0); layout.setSpacing(16)
        home_scroll.setWidget(home_content); outer.addWidget(home_scroll, 1)
        pane, content = card()
        row = QHBoxLayout(); row.addWidget(label('剪贴板接力', 'section')); row.addStretch()
        self.clipboard_send = button('发送本机', lambda: self.clipboard_action(True))
        self.clipboard_use = button('使用手机', lambda: self.clipboard_action(False))
        row.addWidget(self.clipboard_send); row.addWidget(self.clipboard_use); content.addLayout(row)
        self.clipboard_status = label('点击后接力文字或图片，对方直接接收。', 'muted', True)
        content.addWidget(self.clipboard_status); layout.addWidget(pane)
        hero = QHBoxLayout(); hero.setSpacing(14); hero.addWidget(Radar())
        intro = QVBoxLayout(); intro.setSpacing(10)
        self.computer_name = label(self.runtime.peer.name, 'section')
        self.network = label('正在寻找附近设备…', 'status')
        intro.addWidget(self.computer_name); intro.addWidget(self.network)
        intro.addWidget(label('首次连接：在 iPhone 打开近传，点选这台电脑。', 'muted', True))
        hero.addLayout(intro, 1); layout.addLayout(hero)
        layout.addWidget(label('你的设备', 'section'))
        self.target = QComboBox(self); self.target.hide()
        self.target.currentIndexChanged.connect(self.target_changed)
        self.device_cards = {}
        device_scroll = QScrollArea(); device_scroll.setWidgetResizable(True); device_scroll.setFixedHeight(202)
        device_scroll.setVerticalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAlwaysOff)
        device_content = QWidget(); device_content.setObjectName('scrollContent')
        self.devices_layout = QHBoxLayout(device_content); self.devices_layout.setContentsMargins(0, 0, 0, 0); self.devices_layout.setSpacing(14)
        self.devices_empty = label('在 iPhone 打开近传，点选这台电脑即可配对。', 'muted', True)
        self.devices_layout.addWidget(self.devices_empty); self.devices_layout.addStretch()
        device_scroll.setWidget(device_content); layout.addWidget(device_scroll)
        self.nearby = label('正在寻找附近的 iPhone…', 'muted', True); layout.addWidget(self.nearby)
        self.drop = DropZone(self.choose_files); self.drop.files.connect(self.send_files); layout.addWidget(self.drop)
        self.staging, stage = card(); self.staging.setVisible(False)
        self.staged_label = label('', 'section', True); stage.addWidget(self.staged_label)
        self.staged_list = QListWidget(); self.staged_list.setMaximumHeight(105); stage.addWidget(self.staged_list)
        row = QHBoxLayout(); row.addWidget(button('取消等待中的文件', self.clear_staged)); row.addStretch()
        row.addWidget(label('自动发送，可继续添加文件', 'muted'))
        stage.addLayout(row); layout.addWidget(self.staging)
        self.notice = label('选择、拖入或右键“用近传发送”后自动传送；接收设备会被记住。', 'notice', True); layout.addWidget(self.notice)
        row = QHBoxLayout(); row.addWidget(label('正在传送与最近文件', 'section')); row.addStretch()
        self.transfer_speed = label('', 'muted'); row.addWidget(self.transfer_speed)
        row.addWidget(button('全部记录', lambda: self.navigate(1))); layout.addLayout(row)
        scroll = QScrollArea(); scroll.setWidgetResizable(True)
        scroll.setMinimumHeight(160)
        container = QWidget(); container.setObjectName('scrollContent'); self.recent_layout = QVBoxLayout(container); self.recent_layout.setContentsMargins(0,0,0,0)
        self.recent_layout.setSpacing(10); scroll.setWidget(container); layout.addWidget(scroll, 1)
        self.recent_empty = label('发送和接收的文件会出现在这里，点击即可查看。', 'muted', True)
        self.recent_layout.addWidget(self.recent_empty); self.recent_layout.addStretch()

    def history(self):
        layout = self.page('每一份文件，都有着落。', '发送与接收记录保存在本机；重启后仍可继续未完成的传输。')
        row = QHBoxLayout(); row.addStretch(); row.addWidget(button('清除已完成记录', self.clear_completed)); layout.addLayout(row)
        row = QHBoxLayout(); row.addStretch(); row.addWidget(button('打开接收文件夹', self.open_received)); layout.addLayout(row)
        scroll = QScrollArea(); scroll.setWidgetResizable(True)
        container = QWidget(); container.setObjectName('scrollContent'); self.records_layout = QVBoxLayout(container); self.records_layout.setContentsMargins(0, 0, 0, 0)
        self.records_layout.setSpacing(12); scroll.setWidget(container); layout.addWidget(scroll, 1)

    def settings(self):
        outer = self.page('按你的习惯，连接。', '配对和偏好会保存在本机，重新启动仍然有效。')
        scroll = QScrollArea(); scroll.setWidgetResizable(True); container = QWidget()
        layout = QVBoxLayout(container); layout.setContentsMargins(0,0,0,0); layout.setSpacing(16)
        scroll.setWidget(container); outer.addWidget(scroll, 1)
        pane, content = card(); content.addWidget(label('这台电脑', 'section'))
        row = QHBoxLayout(); self.name_edit = QLineEdit(self.runtime.peer.name); self.name_edit.setMaxLength(80)
        row.addWidget(self.name_edit, 1); row.addWidget(button('保存名称', self.rename)); content.addLayout(row)
        self.autostart = QCheckBox('登录 Windows 后自动在托盘运行')
        self.autostart.setEnabled(bool(getattr(sys, 'frozen', False)))
        self.autostart.setChecked(self.autostart_enabled()); self.autostart.toggled.connect(self.set_autostart)
        content.addWidget(self.autostart); layout.addWidget(pane)
        pane, content = card(); content.addWidget(label('文件保存位置', 'section'))
        self.save_path_label = label(str(self.runtime.peer.received_root), 'muted', True)
        self.save_path_label.setTextInteractionFlags(Qt.TextInteractionFlag.TextSelectableByMouse); content.addWidget(self.save_path_label)
        row = QHBoxLayout(); row.addWidget(button('更改文件夹', self.choose_save_path)); row.addWidget(button('打开文件夹', self.open_received)); row.addStretch()
        content.addLayout(row); content.addWidget(label('更改后新接收的文件存入这里；已开始的传输会继续使用原位置。', 'muted', True)); layout.addWidget(pane)
        pane, content = card(); content.addWidget(label('日常接力', 'section'))
        self.clipboard_notice_toggle = QCheckBox('剪贴板发送和接收完成时显示横幅提醒')
        self.clipboard_notice_toggle.setChecked(self.runtime.settings.get('clipboardNotifications', True))
        self.clipboard_notice_toggle.toggled.connect(lambda value: self.runtime.save_settings(clipboardNotifications=value))
        content.addWidget(self.clipboard_notice_toggle)
        content.addWidget(label('在首页点“发送本机”或“使用手机”接力文字和图片。复制后不会自动同步。手机需打开近传并允许粘贴；后台等待期间不会显示成功。', 'muted', True))
        self.shell_toggle = QCheckBox('文件右键菜单显示“用近传发送”')
        self.shell_toggle.setEnabled(bool(getattr(sys, 'frozen', False)))
        self.shell_toggle.setChecked(shell_integration.is_installed()); self.shell_toggle.toggled.connect(self.set_shell_integration)
        content.addWidget(self.shell_toggle)
        content.addWidget(label('Windows 11 中可能位于“显示更多选项”。右键后自动发送到上次选定的设备，无需再次点击发送。', 'muted', True)); layout.addWidget(pane)
        pane, content = card(); content.addWidget(label('已配对设备', 'section'))
        self.paired = QListWidget(); self.paired.setMaximumHeight(125); content.addWidget(self.paired)
        content.addWidget(button('解除所选设备配对', self.forget)); layout.addWidget(pane)
        pane, content = card(); content.addWidget(label('连接帮助', 'section'))
        content.addWidget(label('两端连接同一 Wi-Fi 或可互通局域网。首次运行如有防火墙提示，请允许局域网连接。关闭窗口后，近传留在托盘继续传输。', 'muted', True))
        row = QHBoxLayout(); row.addWidget(button('允许局域网连接', self.firewall)); row.addWidget(button('备用连接信息', self.manual_info)); content.addLayout(row)
        layout.addWidget(pane); layout.addStretch()

    def navigate(self, index):
        self.pages.setCurrentIndex(index)
        for i, item in enumerate(self.nav): item.setChecked(i == index)

    def poll(self):
        if self.snapshot_pending or self.quitting: return
        self.snapshot_pending = True
        def work():
            try: self.events.snapshot.emit(self.runtime.snapshot())
            except Exception:
                logging.exception('Cannot refresh desktop state')
                self.events.snapshot.emit({})
        self.pool.submit(work)

    def apply_snapshot(self, state):
        self.snapshot_pending = False
        if not state or self.quitting: return
        self.current = state; self.computer_name.setText(state['name'])
        notices = state.get('clipboardNotices', [])
        for event in notices:
            message = event.get('message', '接收成功，可以直接粘贴。') + ' · ' + event['device']
            self.clipboard_status.setText(message)
            if event.get('status', 'received') == 'received': self.attention.start()
            if event.get('status') == 'failed' or self.runtime.settings.get('clipboardNotifications', True):
                self.show_banner(message)
                if not self.isVisible() or self.isMinimized():
                    self.tray.showMessage('近传 · 剪贴板接力', message, QSystemTrayIcon.MessageIcon.Information, 4000)
        waiting = self.target.currentData() in state.get('clipboardPending', [])
        for item in (self.clipboard_send, self.clipboard_use):
            item.setEnabled(bool(state['devices']) and not waiting and not self.clipboard_busy)
        self.network.setText('正在连接局域网…' if not state['discovery']['addresses'] else '●  局域网已就绪')
        if state['discovery']['error']: self.network.setText('发现暂不可用 · 查看设置')
        signature = [(item['id'], item['name'], item['online'], item['nearby']) for item in state['devices']]
        if signature != self.device_signature:
            selected = self.target.currentData() or self.runtime.settings.get('sendTarget')
            with QSignalBlocker(self.target):
                self.target.clear(); self.paired.clear()
                if not signature: self.target.addItem('请先在手机点选这台电脑', None)
                elif len(signature) > 1: self.target.addItem('请选择接收设备，选定后自动发送', None)
                for item in state['devices']:
                    status = '已连接' if item['online'] else ('在附近' if item['nearby'] else '等待手机打开近传')
                    self.target.addItem(item['name'] + ' · ' + status, item['id'])
                    self.paired.addItem(item['name'])
                    self.paired.item(self.paired.count() - 1).setData(Qt.ItemDataRole.UserRole, item['id'])
                index = self.target.findData(selected)
                if index >= 0: self.target.setCurrentIndex(index)
            self.device_signature = signature
            self.render_devices(state['devices'])
            self.remember_target()
            paired = {item['id'] for item in state['devices']}
            for path in self.staged_files:
                if path not in self.preparing_files and self.staged_targets[path] not in paired:
                    self.staged_targets[path] = self.target.currentData()
        self.drop.choose.setEnabled(bool(signature))
        unknown = [item['name'] for item in state['discovery']['nearby'] if item['id'] not in {d['id'] for d in state['devices']}]
        self.nearby.setText('附近：' + '、'.join(unknown) + ' · 请在手机点选这台电脑配对' if unknown else
            ('已配对设备会自动连接；手机打开近传即可接收新文件。' if signature else '正在寻找附近的 iPhone，请在手机打开近传。'))
        for item in state['pending']:
            if item['id'] in self.handled: continue
            self.handled.add(item['id']); self.reveal()
            dialog = PairDialog(self, item); self.dialogs[item['id']] = dialog
            dialog.finished.connect(lambda result, key=item['id']: self.decide_pair(key, result == QDialog.DialogCode.Accepted))
            dialog.open()
        live = {item['id'] for item in state['pending']}
        for key in list(self.dialogs):
            if key not in live:
                dialog = self.dialogs.pop(key); dialog.reject()
        records = state['records']
        sample = (time.monotonic(), sum(item.get('transferredBytes', 0) for item in records))
        if self.last_wire_sample:
            seconds = max(.1, sample[0] - self.last_wire_sample[0])
            rate = max(0, (sample[1] - self.last_wire_sample[1]) / seconds)
            self.transfer_speed.setText(size_text(rate) + '/s' if rate > 0 else '')
        self.last_wire_sample = sample
        self.ensure_thumbnails(records)
        completed = {item['id'] for item in records if item['complete']}
        if self.seen_completed is not None:
            for item in records:
                if item['id'] in completed - self.seen_completed:
                    self.show_banner(('已收到：' if item['direction'] == 'incoming' else '已送达：') + item['name'])
                    self.attention.start()
                    self.tray.showMessage('近传 · ' + item['state'], item['name'], QSystemTrayIcon.MessageIcon.Information, 4000)
        self.seen_completed = completed
        record_signature = [(r['id'], r['state'], r['progress']) for r in records]
        if record_signature != self.history_signature:
            self.render_records(records); self.history_signature = record_signature
        self.send_staged()

    def clipboard_action(self, send):
        owner = self.target.currentData()
        if not owner: self.show_banner('请先选择一台已配对手机'); return
        self.clipboard_busy = True
        self.clipboard_send.setEnabled(False); self.clipboard_use.setEnabled(False)
        self.clipboard_status.setText('正在读取本机剪贴板…' if send else '正在请求手机剪贴板…')
        def work():
            try:
                self.runtime.clipboard_action(owner, send)
                self.events.clipboard_queued.emit(send, '')
            except Exception as error:
                self.events.clipboard_queued.emit(send, str(error))
        self.pool.submit(work)

    def clipboard_queued(self, send, error):
        self.clipboard_busy = False
        if error:
            self.clipboard_status.setText(error); self.show_banner(error)
        elif self.runtime.peer.manual_clipboard.pending():
            self.clipboard_status.setText('等待手机接收，请在手机打开近传。' if send else '等待手机发送，请在手机打开近传并允许粘贴。')
        self.poll()

    def position_banner(self):
        width = min(600, max(240, self.banner_host.width() - 64))
        self.clipboard_banner.setFixedWidth(width); self.clipboard_banner.adjustSize()
        self.clipboard_banner.move((self.banner_host.width() - width) // 2,
            max(96, int(self.banner_host.height() * .32) - self.clipboard_banner.height() // 2))

    def show_banner(self, message):
        self.clipboard_banner.setText(message); self.position_banner()
        self.clipboard_banner.show(); self.clipboard_banner.raise_(); self.banner_timer.start(5000)

    def resizeEvent(self, event):
        super().resizeEvent(event)
        if hasattr(self, 'banner_host'): self.position_banner()

    def render_devices(self, devices):
        for widget in self.device_cards.values(): self.devices_layout.removeWidget(widget); widget.deleteLater()
        self.device_cards.clear(); self.devices_empty.setVisible(not devices)
        for index, device in enumerate(devices):
            tile = DeviceCard(device, self.target.currentData() == device['id'])
            tile.chosen.connect(self.select_device); tile.removed.connect(self.forget_device)
            self.devices_layout.insertWidget(index, tile); self.device_cards[device['id']] = tile

    def select_device(self, device):
        self.target.setCurrentIndex(self.target.findData(device))

    def forget_device(self, device):
        self.forget_target(device)

    def render_records(self, records):
        def refresh(layout, cache, chosen):
            keys = [r['id'] for r in chosen]
            for key in list(cache):
                if key not in keys:
                    widget = cache.pop(key); layout.removeWidget(widget); widget.deleteLater()
            for index, record in enumerate(chosen):
                if record['id'] not in cache:
                    tile = TransferTile(record); tile.opened.connect(self.open_record); tile.deleted.connect(self.delete_record); cache[record['id']] = tile
                else: tile = cache[record['id']]; tile.update_record(record)
                if layout.indexOf(tile) != index: layout.insertWidget(index, tile)
        self.recent_empty.setVisible(not records)
        active = [r for r in records if not r['complete']]
        chosen = (active + [r for r in records if r['complete']])[:3]
        refresh(self.recent_layout, self.recent_widgets, chosen)
        refresh(self.records_layout, self.record_widgets, records[:100])
        if not hasattr(self, 'history_empty'):
            self.history_empty = label('还没有传输记录。', 'muted', True); self.records_layout.addWidget(self.history_empty); self.records_layout.addStretch()
        self.history_empty.setVisible(not records)

    def ensure_thumbnails(self, records):
        for record in records:
            if record['id'] in self.thumbnail_jobs or not record['path']: continue
            if record['direction'] == 'incoming' and not record['complete']: continue
            thumbnail = Path(record['folder']) / 'thumbnail.jpg'
            if thumbnail.exists(): continue
            if Path(record['name']).suffix.lower() not in ('.jpg','.jpeg','.png','.gif','.webp','.heic','.heif','.bmp','.tif','.tiff','.mov','.mp4','.m4v','.avi','.mkv','.wmv','.webm'): continue
            self.thumbnail_jobs.add(record['id'])
            def work(value=record, target=thumbnail):
                try: create_thumbnail(value['path'], target)
                except Exception: logging.warning('Media preview unavailable')
                finally: self.events.thumbnail_ready.emit(value['id'])
            self.pool.submit(work)

    def thumbnail_ready(self, key):
        if not self.quitting: self.render_records(self.current.get('records', []))

    def open_record(self, record):
        if not record['path']:
            self.show_record(record, ''); return
        self.notice.setText('正在打开文件详情…')
        def work():
            try: self.events.preview_ready.emit(record, str(preview_file(record)))
            except OSError as error: self.events.error.emit(str(error))
        self.pool.submit(work)

    def show_record(self, record, path):
        if self.quitting: return
        dialog = RecordDialog(self, record, path); dialog.setAttribute(Qt.WidgetAttribute.WA_DeleteOnClose)
        dialog.open()

    def stage_files(self, files):
        if any(not Path(path).is_file() for path in files):
            self.error('请选择文件。文件夹可先压缩为 ZIP 再发送。'); return
        selected = self.target.currentData()
        additions = list(dict.fromkeys(str(Path(path).resolve()) for path in files))
        additions = [path for path in additions if path not in self.staged_files]
        if len(self.staged_files) + len(additions) > 500:
            self.error('一次最多等待 500 个文件，请等队列处理后再添加。'); return
        for path in additions:
            self.staged_files.append(path); self.staged_targets[path] = selected
        self.update_staging(); self.navigate(0); self.reveal()
        self.send_staged()

    def update_staging(self):
        self.staging.setVisible(bool(self.staged_files)); self.staged_list.clear()
        self.staged_label.setText(f'自动发送队列 · {len(self.staged_files)} 个文件')
        for path in self.staged_files: self.staged_list.addItem(Path(path).name)

    def clear_staged(self):
        for path in list(self.staged_files):
            if path not in self.preparing_files: self.unstage_file(path)

    def unstage_file(self, path):
        if path in self.staged_files: self.staged_files.remove(path)
        self.preparing_files.discard(path)
        self.staged_targets.pop(path, None); self.update_staging()

    def remember_target(self):
        device = self.target.currentData()
        if self.runtime.settings.get('sendTarget') != device:
            try: self.runtime.save_settings(sendTarget=device)
            except OSError: logging.warning('Cannot remember send target')

    def target_changed(self):
        for device, tile in self.device_cards.items(): tile.set_selected(device == self.target.currentData())
        self.remember_target()
        device = self.target.currentData()
        paired = {item['id'] for item in self.current.get('devices', [])}
        for path in self.staged_files:
            if path not in self.preparing_files and self.staged_targets[path] not in paired:
                self.staged_targets[path] = device
        self.send_staged()

    def send_staged(self):
        if self.busy or self.quitting or not self.staged_files: return
        if not self.current:
            self.notice.setText('正在恢复已配对设备，随后自动发送…'); return
        device = self.staged_targets[self.staged_files[0]] or self.target.currentData()
        if device not in {item['id'] for item in self.current.get('devices', [])}:
            self.notice.setText('文件已排队，请配对或选择接收设备，随后自动发送。'); return
        files = [path for path in self.staged_files if self.staged_targets[path] in (None, device)]
        self.prepare_files(files, device)

    def choose_save_path(self):
        selected = QFileDialog.getExistingDirectory(self, '选择接收文件保存位置', str(self.runtime.peer.received_root))
        if selected:
            try:
                self.runtime.save_settings(savePath=selected); self.save_path_label.setText(str(self.runtime.peer.received_root))
            except OSError as error: self.error('无法使用此文件夹：' + str(error))

    def set_shell_integration(self, enabled):
        try:
            if enabled: shell_integration.install(sys.executable)
            else: shell_integration.remove()
            self.runtime.save_settings(shellIntegration=enabled)
        except OSError as error: self.error('无法更新右键菜单：' + str(error))

    def decide_pair(self, request_id, approve):
        self.dialogs.pop(request_id, None)
        if self.runtime.peer.decide_pair(request_id, approve) and approve:
            self.notice.setText('配对成功。现在可以选择设备并发送文件。')
        self.poll()

    def choose_files(self):
        files, _ = QFileDialog.getOpenFileNames(self, '选择要发送的文件')
        if files: self.send_files(files)

    def send_files(self, files):
        self.stage_files(files)

    def prepare_files(self, files, device):
        self.busy = True; self.preparing_files = set(files)
        self.notice.setText('正在准备原文件并自动发送，可以继续添加文件。')
        def work():
            count = 0; failed = []
            for path in files:
                try:
                    self.runtime.peer.offer(path, recipients=[device], thumbnailer=create_thumbnail); count += 1
                except Exception as error:
                    logging.exception('Cannot prepare file')
                    failed.append(Path(path).name + '：' + str(error))
                finally:
                    self.events.queued.emit(path)
            message = '\n'.join(failed[:3])
            if len(failed) > 3: message += f'\n另有 {len(failed) - 3} 个文件准备失败。'
            self.events.sent.emit(count, message)
        self.pool.submit(work)

    def sent(self, count, failure=''):
        self.busy = False; self.preparing_files.clear()
        self.notice.setText(f'已添加 {count} 个文件。手机打开近传后会自动接收；开始后可切换应用。'); self.poll()
        if failure: self.error('部分文件未能发送，请重新选择：\n' + failure)
        self.send_staged()

    def error(self, text):
        self.notice.setText(text)
        QMessageBox.warning(self, '近传', text)

    def rename(self):
        name = self.name_edit.text().strip()
        if not name: return
        self.runtime.save_settings(name=name); self.computer_name.setText(name)

    def forget(self):
        item = self.paired.currentItem()
        if not item: return
        if QMessageBox.question(self, '解除配对', '解除与“' + item.text() + '”的配对？下次连接需要重新确认。') == QMessageBox.StandardButton.Yes:
            self.runtime.peer.forget(item.data(Qt.ItemDataRole.UserRole)); self.poll()

    def forget_target(self, device=None):
        device = device or self.target.currentData()
        if not device: return
        name = next((d['name'] for d in self.current.get('devices', []) if d['id'] == device), '此设备')
        if QMessageBox.question(self, '删除已配对设备', '删除“' + name + '”？该设备将无法继续传输，下次连接需要重新配对。') == QMessageBox.StandardButton.Yes:
            self.runtime.peer.forget(device); self.poll()

    def delete_record(self, record):
        if QMessageBox.question(self, '删除传输记录', '删除“' + record['name'] + '”的记录？\n未完成的任务将停止，已接收的原文件会保留。') != QMessageBox.StandardButton.Yes: return
        self._delete_records([record])

    def clear_completed(self):
        records = [r for r in self.current.get('records', []) if r['complete']]
        if not records: return
        if QMessageBox.question(self, '清除已完成记录', f'清除 {len(records)} 条已完成记录？已接收的原文件会保留。') != QMessageBox.StandardButton.Yes: return
        self._delete_records(records)

    def _delete_records(self, records):
        def work():
            try:
                for record in records: self.runtime.peer.delete_record(record['direction'], record['id'])
                self.events.snapshot.emit(self.runtime.snapshot())
            except Exception as error: self.events.error.emit('删除记录失败：' + str(error))
        self.pool.submit(work)

    def open_received(self): QDesktopServices.openUrl(QUrl.fromLocalFile(str(self.runtime.peer.received_root)))

    def manual_info(self):
        discovery = self.current.get('discovery', {})
        addresses = discovery.get('addresses', [])
        with self.runtime.peer.lock: self.runtime.peer.rotate_code(); code = self.runtime.peer.code
        text = '\n'.join('https://' + address + ':' + str(self.runtime.server.server_port) for address in addresses)
        text += '\n\n备用验证码（5 分钟）：' + code + '\n\n证书指纹：\n' + self.runtime.peer.fingerprint
        if discovery.get('error'): text += '\n\n自动发现提示：' + discovery['error']
        dialog = QDialog(self); dialog.setWindowTitle('备用连接信息'); dialog.resize(560, 360)
        layout = QVBoxLayout(dialog); edit = QPlainTextEdit(text); edit.setReadOnly(True); layout.addWidget(edit)
        layout.addWidget(button('关闭', dialog.accept)); dialog.exec()

    def firewall(self):
        if os.name != 'nt' or not getattr(sys, 'frozen', False):
            QMessageBox.information(self, '局域网连接', '请在打包后的近传桌面程序中使用此按钮。'); return
        executable = sys.executable.replace("'", "''")
        script = self.runtime.root / 'allow-lan.ps1'
        # Only this executable, scoped to the local subnet; no profile changes or firewall disabling.
        script.write_text("$ErrorActionPreference = 'Stop'\n" +
            f"$app = '{executable}'\n" +
            "Get-NetFirewallRule -Name 'NearTransfer-Local-*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule\n" +
            "New-NetFirewallRule -Name 'NearTransfer-Local-TCP' -DisplayName '近传 局域网传输' -Direction Inbound -Action Allow -Program $app -Protocol TCP -RemoteAddress LocalSubnet -Profile Any\n" +
            "New-NetFirewallRule -Name 'NearTransfer-Local-UDP' -DisplayName '近传 局域网发现' -Direction Inbound -Action Allow -Program $app -Protocol UDP -LocalPort 5353 -RemoteAddress LocalSubnet -Profile Any\n", 'utf-8-sig')
        code = ctypes.windll.shell32.ShellExecuteW(None, 'runas', 'powershell.exe', f'-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{script}"', None, 0)
        if code <= 32: QMessageBox.information(self, '未更改设置', '未获得 Windows 管理员确认。你仍可在系统防火墙中手动允许近传。')
        else: QMessageBox.information(self, '已请求 Windows 授权', '确认系统提示后，将仅允许近传与本地子网连接。随后在手机重新打开近传。')

    def autostart_enabled(self):
        if os.name != 'nt': return False
        try:
            import winreg
            with winreg.OpenKey(winreg.HKEY_CURRENT_USER, r'Software\Microsoft\Windows\CurrentVersion\Run') as key:
                return winreg.QueryValueEx(key, 'NearTransfer')[0] == f'"{sys.executable}" --tray'
        except OSError: return False

    def set_autostart(self, enabled):
        if os.name != 'nt' or not getattr(sys, 'frozen', False): return
        try:
            import winreg
            with winreg.CreateKey(winreg.HKEY_CURRENT_USER, r'Software\Microsoft\Windows\CurrentVersion\Run') as key:
                if enabled: winreg.SetValueEx(key, 'NearTransfer', 0, winreg.REG_SZ, f'"{sys.executable}" --tray')
                else:
                    try: winreg.DeleteValue(key, 'NearTransfer')
                    except FileNotFoundError: pass
        except OSError as error: self.error('无法更新启动设置：' + str(error))

    def reveal(self): self.showNormal(); self.raise_(); self.activateWindow()

    def closeEvent(self, event):
        if self.quitting: event.accept(); return
        if not QSystemTrayIcon.isSystemTrayAvailable():
            self.quit_app()
            if self.quitting: event.accept()
            else: event.ignore()
            return
        event.ignore(); self.hide()
        self.tray.showMessage('近传仍在后台运行', '可在任务栏托盘重新打开，或右键退出。', QSystemTrayIcon.MessageIcon.Information, 3000)

    def quit_app(self):
        if self.busy:
            QMessageBox.information(self, '正在准备文件', '请等待文件准备完成后再退出。关闭窗口可继续在后台运行。'); return
        self.attention.stop()
        self.quitting = True; self.timer.stop(); self.tray.hide()
        self.pool.shutdown(wait=True, cancel_futures=True)
        self.runtime.close(); QApplication.quit()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--tray', action='store_true')
    parser.add_argument('--data')
    parser.add_argument('--send', nargs='+', default=[])
    args = parser.parse_args()
    root = Path(args.data) if args.data else default_data_root()
    root.mkdir(parents=True, exist_ok=True)
    logging.basicConfig(filename=root / 'desktop.log', level=logging.WARNING, encoding='utf-8')
    app = QApplication(sys.argv); app.setApplicationName('NearTransfer'); app.setStyle('Fusion'); app.setStyleSheet(STYLE)
    app.setFont(QFont('Microsoft YaHei UI', 10)); app.setQuitOnLastWindowClosed(False)
    name = 'NearTransfer-' + hashlib.sha256(str(root.resolve()).encode()).hexdigest()[:20]
    client = QLocalSocket(); client.connectToServer(name)
    if client.waitForConnected(500):
        client.write(shell_integration.encode_message(args.send)); client.flush(); client.waitForBytesWritten(1000)
        if args.send:
            if not client.waitForReadyRead(3000): return 1
            try: return 0 if json.loads(bytes(client.readAll())).get('accepted', 0) == len(args.send) else 1
            except ValueError: return 1
        return 0
    local = QLocalServer(); QLocalServer.removeServer(name)
    if not local.listen(name):
        QMessageBox.warning(None, '近传', '已有近传实例正在启动，请稍后重试。'); return 1
    try: runtime = DesktopRuntime(root, clipboard_default=True)
    except Exception:
        logging.exception('Cannot start desktop')
        QMessageBox.critical(None, '近传暂时无法启动', '请检查用户文件夹是否可写，或重新打开。诊断记录保存在本地 NearTransfer 文件夹中。'); return 1
    if getattr(sys, 'frozen', False) and runtime.settings.get('shellIntegration', True):
        try: shell_integration.install(sys.executable)
        except OSError: logging.warning('Explorer shortcut unavailable')
    icon = app_icon(); app.setWindowIcon(icon)
    window = MainWindow(runtime, icon)
    connections = set()
    def activate():
        while local.hasPendingConnections():
            connection = local.nextPendingConnection(); connections.add(connection); buffer = bytearray()
            def read(conn=connection, pending=buffer):
                pending.extend(bytes(conn.readAll()))
                if len(pending) > 1024 * 1024: conn.disconnectFromServer(); return
                if b'\n' not in pending: return
                try:
                    files = shell_integration.decode_message(bytes(pending).split(b'\n',1)[0])
                    if files: window.stage_files(files)
                    else: window.reveal()
                    conn.write(json.dumps({'accepted': len(files)}).encode() + b'\n'); conn.flush()
                except (ValueError, OSError):
                    logging.warning('Invalid file shortcut request')
                    conn.write(b'{"accepted":0}\n'); conn.flush()
                conn.disconnectFromServer()
            def disconnected(conn=connection):
                connections.discard(conn); conn.deleteLater()
            connection.readyRead.connect(read); connection.disconnected.connect(disconnected)
            read()
    local.newConnection.connect(activate)
    if args.send: window.stage_files(args.send)
    if not args.tray or args.send or not QSystemTrayIcon.isSystemTrayAvailable(): window.show()
    return app.exec()


if __name__ == '__main__': sys.exit(main())
