"""File-first desktop components. Original files always open with their real suffix."""
from pathlib import Path
import os
import shutil
import threading
from PySide6.QtCore import Qt, Signal, QUrl, QRectF, QPointF
from PySide6.QtGui import QDesktopServices, QPixmap, QPainter, QPainterPath, QColor, QPen, QLinearGradient
from PySide6.QtWidgets import (QDialog, QFrame, QHBoxLayout, QLabel, QProgressBar,
                              QPushButton, QVBoxLayout)


class PhoneOrb(QPushButton):
    def __init__(self, callback):
        super().__init__(); self.setFixedSize(112, 112)
        self.setCursor(Qt.CursorShape.PointingHandCursor); self.clicked.connect(callback)
        self.selected = False; self.online = False

    def paintEvent(self, event):
        painter = QPainter(self); painter.setRenderHint(QPainter.RenderHint.Antialiasing)
        box = QRectF(6, 4, 96, 96)
        gradient = QLinearGradient(18, 6, 80, 100)
        gradient.setColorAt(0, QColor('#edf8ff')); gradient.setColorAt(1, QColor('#cfe6fb' if self.selected else '#e9f0f8'))
        painter.setBrush(gradient); painter.setPen(QPen(QColor('#bdcfe2'), 1)); painter.drawEllipse(box)
        painter.setBrush(Qt.BrushStyle.NoBrush); painter.setPen(QPen(QColor('#ffffff'), 1.5)); painter.drawEllipse(box.adjusted(1.5, 1.5, -1.5, -1.5))
        painter.setBrush(QColor('#b5dbfc' if self.selected else '#dae6f1'))
        painter.setPen(QPen(QColor('#0784ed' if self.selected else '#6586a9'), 3.2))
        painter.drawRoundedRect(QRectF(39, 26, 30, 49), 6, 6)
        painter.setPen(QPen(QColor('#0784ed' if self.selected else '#6586a9'), 2.5, Qt.PenStyle.SolidLine, Qt.PenCapStyle.RoundCap))
        painter.drawLine(QPointF(49, 31), QPointF(59, 31)); painter.drawLine(QPointF(49, 69), QPointF(59, 69))
        if self.selected:
            painter.setBrush(QColor('#2ec95c')); painter.setPen(QPen(QColor('white'), 3))
            painter.drawEllipse(QPointF(90, 88), 15, 15)
            painter.setPen(QPen(QColor('white'), 2.8, Qt.PenStyle.SolidLine, Qt.PenCapStyle.RoundCap))
            painter.drawLine(QPointF(83, 88), QPointF(88, 93)); painter.drawLine(QPointF(88, 93), QPointF(97, 82))
        painter.end()


class DeviceCard(QFrame):
    chosen = Signal(str)
    removed = Signal(str)
    def __init__(self, device, selected=False):
        super().__init__(); self.device_id = device['id']; self.setFixedWidth(154)
        self.setObjectName('deviceCard')
        layout = QVBoxLayout(self); layout.setContentsMargins(4, 0, 4, 0); layout.setSpacing(4)
        self.orb = PhoneOrb(lambda: self.chosen.emit(self.device_id)); layout.addWidget(self.orb, alignment=Qt.AlignmentFlag.AlignHCenter)
        self.orb.setAccessibleName('选择接收设备 ' + device['name'])
        self.name = QPushButton(device['name']); self.name.setObjectName('deviceName')
        self.name.setToolTip(device['name']); self.name.clicked.connect(lambda: self.chosen.emit(self.device_id)); layout.addWidget(self.name)
        status = '已连接' if device['online'] else ('在附近' if device['nearby'] else '等待打开近传')
        self.status = QLabel(status); self.status.setAlignment(Qt.AlignmentFlag.AlignCenter)
        self.status.setStyleSheet('color: #80b8e8; font-size: 12px;'); layout.addWidget(self.status)
        remove = QPushButton('删除设备'); remove.setObjectName('removeDevice')
        remove.setAccessibleName('删除已配对设备 ' + device['name'])
        remove.setCursor(Qt.CursorShape.PointingHandCursor); remove.clicked.connect(lambda: self.removed.emit(self.device_id)); layout.addWidget(remove)
        self.orb.online = device['online']; self.set_selected(selected)
        self.setAccessibleName(device['name'] + ' ' + status)

    def set_selected(self, selected):
        self.orb.selected = selected; self.orb.update()
        self.name.setStyleSheet('color: ' + ('#0784ed' if selected else '#536b85') + '; font-weight: 600;')


def bytes_text(size):
    for unit in ('B', 'KB', 'MB', 'GB', 'TB'):
        if size < 1024 or unit == 'TB':
            return f'{size:.1f} {unit}' if unit != 'B' else f'{size} B'
        size /= 1024


def thumbnail_pixmap(path, edge):
    source = QPixmap(str(path))
    if source.isNull(): return source
    scaled = source.scaled(edge, edge, Qt.AspectRatioMode.KeepAspectRatioByExpanding,
                           Qt.TransformationMode.SmoothTransformation)
    result = QPixmap(edge, edge); result.fill(Qt.GlobalColor.transparent)
    painter = QPainter(result); painter.setRenderHint(QPainter.RenderHint.Antialiasing)
    clip = QPainterPath(); clip.addRoundedRect(0, 0, edge, edge, 12, 12); painter.setClipPath(clip)
    painter.drawPixmap((edge - scaled.width()) // 2, (edge - scaled.height()) // 2, scaled)
    painter.end(); return result


_preview_lock = threading.Lock()


def preview_file(record):
    with _preview_lock: return _preview_file(record)


def _preview_file(record):
    path = Path(record['path'])
    if not path.is_file(): raise OSError('原文件尚未接收完成，或已被移动。')
    if record['direction'] == 'incoming': return path
    target = Path(record['folder']) / 'Preview' / record['name']
    if not target.exists():
        target.parent.mkdir(exist_ok=True)
        # A hard link would let an external editor modify the immutable payload
        # while the receiver is still checking its original chunk hashes.
        temporary = target.with_suffix(target.suffix + '.tmp')
        shutil.copyfile(path, temporary); temporary.replace(target)
    return target


class TransferTile(QFrame):
    opened = Signal(dict)
    deleted = Signal(dict)
    def __init__(self, record):
        super().__init__(); self.setObjectName('fileCard')
        self.setCursor(Qt.CursorShape.PointingHandCursor)
        row = QHBoxLayout(self); row.setContentsMargins(16, 14, 16, 14); row.setSpacing(16)
        self.thumb = QLabel(); self.thumb.setFixedSize(66, 66); self.thumb.setAlignment(Qt.AlignmentFlag.AlignCenter)
        self.thumb.setObjectName('fileIcon'); row.addWidget(self.thumb)
        text = QVBoxLayout(); text.setSpacing(7)
        top = QHBoxLayout(); self.name = QLabel(); self.name.setTextFormat(Qt.TextFormat.PlainText)
        self.name.setObjectName('fileName'); self.name.setMinimumWidth(0)
        self.name.setWordWrap(True); top.addWidget(self.name, 1)
        self.percent = QLabel(); self.percent.setObjectName('percent'); top.addWidget(self.percent)
        text.addLayout(top)
        self.progress = QProgressBar(); self.progress.setTextVisible(False); text.addWidget(self.progress)
        self.info = QLabel(); self.info.setTextFormat(Qt.TextFormat.PlainText); self.info.setObjectName('muted')
        text.addWidget(self.info); row.addLayout(text, 1)
        self.open = QPushButton('查看'); self.open.setCursor(Qt.CursorShape.PointingHandCursor)
        self.open.clicked.connect(lambda: self.opened.emit(self.record)); row.addWidget(self.open)
        self.delete = QPushButton('删除'); self.delete.setToolTip('删除记录；保留已接收的原文件')
        self.delete.setCursor(Qt.CursorShape.PointingHandCursor)
        self.delete.clicked.connect(lambda: self.deleted.emit(self.record)); row.addWidget(self.delete)
        self.update_record(record)

    def update_record(self, record):
        self.record = record; self.name.setText(record['name']); self.name.setToolTip(record['name'])
        self.percent.setText('完成' if record['complete'] else str(record['progress']) + '%')
        self.progress.setValue(record['progress'])
        self.info.setText(('↓ 接收自 ' if record['direction'] == 'incoming' else '↑ 发送到 ') +
                          record['devices'] + '  ·  ' + bytes_text(record['size']) + '  ·  ' + record['state'])
        self.info.setWordWrap(True)
        thumbnail = Path(record['folder']) / 'thumbnail.jpg'
        pixmap = thumbnail_pixmap(thumbnail, 66)
        if not pixmap.isNull(): self.thumb.setPixmap(pixmap)
        else:
            suffix = Path(record['name']).suffix.lower()
            self.thumb.setText('▶' if suffix in ('.mov', '.mp4', '.m4v', '.avi', '.mkv') else
                               ('▧' if suffix in ('.jpg', '.jpeg', '.png', '.heic', '.webp') else '文'))
        self.setAccessibleName(record['name'] + ' ' + record['state'])

    def mouseReleaseEvent(self, event):
        if event.button() == Qt.MouseButton.LeftButton: self.opened.emit(self.record)
        super().mouseReleaseEvent(event)


class RecordDialog(QDialog):
    def __init__(self, parent, record, path):
        super().__init__(parent); self.setWindowTitle('文件详情 · 近传'); self.resize(620, 540)
        layout = QVBoxLayout(self); layout.setContentsMargins(28, 28, 28, 28); layout.setSpacing(18)
        thumbnail = Path(record['folder']) / 'thumbnail.jpg'
        preview = QLabel(); preview.setAlignment(Qt.AlignmentFlag.AlignCenter); preview.setMinimumHeight(240)
        # Use the full image for a larger preview, and the cached frame for video.
        pixmap = QPixmap(str(thumbnail))
        if not pixmap.isNull(): preview.setPixmap(pixmap.scaled(560, 300, Qt.AspectRatioMode.KeepAspectRatio, Qt.TransformationMode.SmoothTransformation))
        else: preview.setText('原文件' if path else '正在接收，完成后即可打开')
        layout.addWidget(preview)
        name = QLabel(record['name']); name.setTextFormat(Qt.TextFormat.PlainText); name.setWordWrap(True)
        name.setObjectName('section'); name.setTextInteractionFlags(Qt.TextInteractionFlag.TextSelectableByMouse); layout.addWidget(name)
        info = QLabel(bytes_text(record['size']) + '  ·  ' + record['state']); info.setObjectName('muted'); layout.addWidget(info)
        if path:
            location = QLabel(str(path)); location.setTextFormat(Qt.TextFormat.PlainText); location.setWordWrap(True)
            location.setObjectName('muted'); location.setTextInteractionFlags(Qt.TextInteractionFlag.TextSelectableByMouse); layout.addWidget(location)
        row = QHBoxLayout(); row.addStretch()
        if path:
            folder = QPushButton('打开所在文件夹'); folder.clicked.connect(lambda: QDesktopServices.openUrl(QUrl.fromLocalFile(str(Path(path).parent))))
            row.addWidget(folder)
            open_file = QPushButton('打开原文件'); open_file.setObjectName('primary')
            open_file.clicked.connect(lambda: QDesktopServices.openUrl(QUrl.fromLocalFile(str(path)))); row.addWidget(open_file)
        done = QPushButton('关闭'); done.clicked.connect(self.accept); row.addWidget(done); layout.addLayout(row)
