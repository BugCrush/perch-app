// Share as image: the whole conversation the screen has loaded, drawn as one tall picture
// (Android's own scrolling screenshot cannot scroll a Flutter app) and handed to the share
// panel. The same message widgets are laid out off screen, a few per frame, in an overlay
// entry outside the visible area (the conversation's lazy list only lays out what is near
// the screen); then the picture is cut into parts between messages, each at most
// [maxPartPixels] tall. Nothing leaves the phone except through the share panel: the files
// go to the app's cache folder and are deleted after sharing (and at the next start).
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import 'glass/mosaic.dart';
import 'glass/widgets.dart';

/// The tallest part, in image pixels: taller pictures are hard on Android's decoders and
/// on GPU texture limits (often 16,384).
const maxPartPixels = 12000;

/// The image's pixels per logical pixel: the phone's own, at most this.
const maxShotPixelRatio = 3.0;

/// The band over each part when a conversation is cut into several ("2 of 3").
const partBandHeight = 30.0;

/// Conversation items laid out per frame while the picture is made.
const itemsPerFrame = 4;

/// One finished picture: a PNG.
class SharedImage {
  final String name;
  final Uint8List png;
  final int width;
  final int height;
  const SharedImage({required this.name, required this.png, required this.width, required this.height});
}

/// Hands finished pictures to the share panel (replaced in tests).
typedef ShareImages = Future<void> Function(List<SharedImage> images, {required String subject});

/// What Share as image uses to share the pictures.
ShareImages shareImages = _shareThroughSystem;

/// Where the pictures are written before sharing (replaced in tests; null: the app's cache
/// folder).
Future<Directory> Function()? shareImageFolder;

const _folderName = 'perch-share';

Future<Directory> _folder() async {
  final custom = shareImageFolder;
  if (custom != null) return custom();
  return Directory('${(await getTemporaryDirectory()).path}${Platform.pathSeparator}$_folderName');
}

Future<void> _shareThroughSystem(List<SharedImage> images, {required String subject}) async {
  await clearSharedImages();
  final dir = await _folder();
  await dir.create(recursive: true);
  final files = <File>[];
  try {
    for (final i in images) {
      final f = File('${dir.path}${Platform.pathSeparator}${i.name}');
      await f.writeAsBytes(i.png, flush: true);
      files.add(f);
    }
    await SharePlus.instance.share(ShareParams(
      files: [for (final f in files) XFile(f.path, mimeType: 'image/png')],
      subject: subject,
    ));
  } finally {
    // The share panel took its own copy (share_plus copies into cache/share_plus).
    for (final f in files) {
      try {
        await f.delete();
      } catch (_) {}
    }
  }
}

/// Deletes pictures left from an earlier share: ours, and share_plus's copies of them
/// (only files named like ours). Called at start and before each share.
Future<void> clearSharedImages() async {
  if (kIsWeb) return;
  try {
    final ours = await _folder();
    if (await ours.exists()) await ours.delete(recursive: true);
    if (shareImageFolder != null) return;
    final copies = Directory('${(await getTemporaryDirectory()).path}${Platform.pathSeparator}share_plus');
    if (!await copies.exists()) return;
    await for (final f in copies.list()) {
      final name = f.uri.pathSegments.isEmpty ? '' : f.uri.pathSegments.last;
      if (f is File && name.startsWith('perch-') && name.endsWith('.png')) await f.delete();
    }
  } catch (_) {
    // Nothing to clear, or the folder is gone: fine.
  }
}

/// What a picture shows: a small header, the conversation's items, a footer.
class ConversationShot {
  /// The session's name, its machine, and when it was shared.
  final String title;
  final String machine;
  final String date;

  /// The conversation's items, oldest first, each built as on screen.
  final List<Widget> items;
  const ConversationShot({required this.title, required this.machine, required this.date, required this.items});
}

/// Follows making a picture and stops it.
class ShotProgress extends ChangeNotifier {
  double _fraction = 0;
  bool _cancelled = false;

  /// From 0 to 1.
  double get fraction => _fraction;
  bool get cancelled => _cancelled;

  set fraction(double v) {
    if (v == _fraction) return;
    _fraction = v;
    notifyListeners();
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    notifyListeners();
  }
}

/// Where each part of a picture [total] logical pixels tall starts and ends, cut between
/// items (each a `(top, bottom)` span), each part at most [max] tall. An item taller than
/// [max] by itself gets parts of its own, cut through it (nothing else can be done).
List<({double top, double bottom})> splitBetween(List<({double top, double bottom})> items, double total, double max) {
  final parts = <({double top, double bottom})>[];
  var start = 0.0;
  for (final it in items) {
    if (it.bottom - start > max && it.top > start) {
      parts.add((top: start, bottom: it.top));
      start = it.top;
    }
    while (it.bottom - start > max) {
      parts.add((top: start, bottom: start + max));
      start += max;
    }
  }
  if (total > start || parts.isEmpty) parts.add((top: start, bottom: math.max(total, start)));
  return parts;
}

/// A file name for part [part] of [count] of a picture of [title].
String shotFileName(String title, {int part = 1, int count = 1}) {
  var slug = title.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '-').replaceAll(RegExp(r'^-+|-+$'), '');
  if (slug.length > 40) slug = slug.substring(0, 40).replaceAll(RegExp(r'-+$'), '');
  if (slug.isEmpty) slug = 'conversation';
  return count == 1 ? 'perch-$slug.png' : 'perch-$slug-$part-of-$count.png';
}

/// Draws [shot] off screen over [context] and returns its parts as PNGs; null when
/// [progress] was cancelled. [width] (logical) defaults to the screen's, [pixelRatio] to
/// the phone's (at most [maxShotPixelRatio]).
Future<List<SharedImage>?> renderConversationImages(BuildContext context, ConversationShot shot,
    {ShotProgress? progress, double? width, double? pixelRatio, int maxPixels = maxPartPixels}) async {
  final p = progress ?? ShotProgress();
  final w = width ?? MediaQuery.sizeOf(context).width;
  final ratio = pixelRatio ?? math.min(View.of(context).devicePixelRatio, maxShotPixelRatio);
  final overlay = Overlay.of(context, rootOverlay: true);
  final media = MediaQuery.of(context);
  final host = _ShotHost(shot, w, media);
  final entry = OverlayEntry(builder: (_) => host.build());
  overlay.insert(entry);
  try {
    final n = host.items.length;
    // A few items a frame: the screen stays responsive however long the conversation.
    while (host.count.value < n) {
      if (p.cancelled) return null;
      host.count.value = math.min(n, host.count.value + itemsPerFrame);
      await _frame();
      p.fraction = 0.7 * host.count.value / n;
    }
    // Pictures already decoded (attachments shown on screen) appear within a frame or two.
    for (var i = 0; i < 3; i++) {
      await _frame();
    }
    if (p.cancelled) return null;
    final boundary = host.boundary.currentContext?.findRenderObject();
    if (boundary is! _RenderShotBoundary || !boundary.hasSize) return null;
    final total = boundary.size.height;
    final spans = <({double top, double bottom})>[];
    for (final k in host.keys) {
      final box = k.currentContext?.findRenderObject();
      if (box is! RenderBox || !box.hasSize) continue;
      final top = box.localToGlobal(Offset.zero, ancestor: boundary).dy;
      spans.add((top: top, bottom: top + box.size.height));
    }
    final whole = maxPixels / ratio;
    final parts = total <= whole ? [(top: 0.0, bottom: total)] : splitBetween(spans, total, whole - partBandHeight);
    final out = <SharedImage>[];
    for (var i = 0; i < parts.length; i++) {
      if (p.cancelled) return null;
      final part = parts[i];
      final rect = Rect.fromLTRB(0, part.top, w, part.bottom);
      var image = await boundary.region(rect, ratio);
      if (parts.length > 1) {
        final banded = await _withBand(image, ratio, '${shot.title} · ${i + 1} of ${parts.length}');
        image.dispose();
        image = banded;
      }
      try {
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        if (data == null) return null;
        out.add(SharedImage(
          name: shotFileName(shot.title, part: i + 1, count: parts.length),
          png: data.buffer.asUint8List(),
          width: image.width,
          height: image.height,
        ));
      } finally {
        image.dispose();
      }
      p.fraction = 0.7 + 0.3 * (i + 1) / parts.length;
    }
    if (p.cancelled) return null;
    return out;
  } finally {
    entry.remove();
    entry.dispose();
    host.dispose();
  }
}

/// Waits for the next frame (one is asked for).
Future<void> _frame() {
  WidgetsBinding.instance.scheduleFrame();
  return WidgetsBinding.instance.endOfFrame;
}

/// [image] under a band that names the part ("Fix login · 2 of 3").
Future<ui.Image> _withBand(ui.Image image, double ratio, String label) async {
  final band = (partBandHeight * ratio).round();
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  final w = image.width.toDouble();
  canvas.drawRect(Rect.fromLTWH(0, 0, w, band.toDouble()), Paint()..color = G.deep);
  canvas.drawImage(image, Offset(0, band.toDouble()), Paint());
  final text = TextPainter(
    text: TextSpan(text: label, style: gSans(12 * ratio, FontWeight.w700, color: G.muted)),
    textDirection: TextDirection.ltr,
    maxLines: 1,
    ellipsis: '…',
  )..layout(maxWidth: w - 40 * ratio);
  text.paint(canvas, Offset(20 * ratio, (band - text.height) / 2));
  text.dispose();
  final picture = recorder.endRecording();
  try {
    return await picture.toImage(image.width, image.height + band);
  } finally {
    picture.dispose();
  }
}

/// The off-screen copy of the conversation in the overlay.
class _ShotHost {
  final ConversationShot shot;
  final double width;
  final MediaQueryData media;
  final count = ValueNotifier<int>(0);
  final boundary = GlobalKey();
  late final List<Widget> items = [_header(), ...shot.items, _footer()];
  late final List<GlobalKey> keys = [for (var i = 0; i < items.length; i++) GlobalKey()];

  _ShotHost(this.shot, this.width, this.media);

  void dispose() => count.dispose();

  Widget _header() => Padding(
        padding: const EdgeInsets.fromLTRB(20, 24, 20, 4),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(shot.title, style: gSerif(26, w: FontWeight.w500, height: 1.15)),
          const SizedBox(height: 6),
          Text('${shot.machine} · ${shot.date}', style: gSans(13, FontWeight.w600, color: G.muted)),
          const SizedBox(height: 14),
          Container(height: 1, color: const Color(0x1FFFFFFF)),
        ]),
      );

  Widget _footer() => Padding(
        padding: const EdgeInsets.fromLTRB(20, 28, 20, 22),
        child: Column(children: [
          Container(height: 1, color: const Color(0x1FFFFFFF)),
          const SizedBox(height: 14),
          Center(child: Text('Shared from Perch', style: gSans(12.5, FontWeight.w700, color: G.muted))),
        ]),
      );

  Widget build() => Positioned(
        // Left of the screen: laid out and painted, never seen or touched.
        left: -(width + 400),
        top: 0,
        width: width,
        child: IgnorePointer(
          child: ExcludeSemantics(
            child: TickerMode(
              enabled: false,
              child: MediaQuery(
                data: media.copyWith(
                  size: Size(width, media.size.height),
                  padding: EdgeInsets.zero,
                  viewPadding: EdgeInsets.zero,
                  viewInsets: EdgeInsets.zero,
                ),
                child: DefaultTextStyle(
                  style: gSans(15, FontWeight.w500),
                  child: _ShotBoundary(
                    key: boundary,
                    child: ColoredBox(
                      color: G.panel,
                      child: ValueListenableBuilder<int>(
                        valueListenable: count,
                        builder: (context, n, _) {
                          final last = items.length - 1;
                          return Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
                            for (var i = 0; i < n; i++)
                              KeyedSubtree(
                                key: keys[i],
                                child: i == 0 || i == last
                                    ? items[i]
                                    : Padding(padding: const EdgeInsets.fromLTRB(20, 16, 20, 0), child: items[i]),
                              ),
                          ]);
                        },
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
}

/// A repaint boundary that can picture any band of itself.
class _ShotBoundary extends SingleChildRenderObjectWidget {
  const _ShotBoundary({super.key, super.child});
  @override
  RenderObject createRenderObject(BuildContext context) => _RenderShotBoundary();
}

class _RenderShotBoundary extends RenderRepaintBoundary {
  /// The part of this boundary inside [rect] (its own coordinates) as an image.
  Future<ui.Image> region(Rect rect, double pixelRatio) => (layer! as OffsetLayer).toImage(rect, pixelRatio: pixelRatio);
}

/// Share as image: makes the picture (a sheet shows how far it got, with Cancel) and hands
/// it to the share panel.
Future<void> shareConversationAsImage(BuildContext context, ConversationShot shot) async {
  final progress = ShotProgress();
  var finished = false;
  final navigator = Navigator.of(context);
  // Closing the sheet any way but by finishing (Cancel, a tap outside, Back) stops it.
  final sheet = showGlassSheet<void>(context, (_) => ShotProgressSheet(progress: progress)).then((_) {
    if (!finished) progress.cancel();
  });
  List<SharedImage>? images;
  Object? failure;
  try {
    images = await renderConversationImages(context, shot, progress: progress);
  } catch (e) {
    failure = e;
  }
  finished = true;
  if (!progress.cancelled && navigator.mounted) navigator.pop();
  await sheet;
  if (!context.mounted) return;
  if (failure != null) {
    say(context, 'Could not make the picture');
    return;
  }
  if (images == null || images.isEmpty || progress.cancelled) return;
  try {
    await shareImages(images, subject: shot.title);
  } catch (_) {
    if (context.mounted) say(context, 'Could not open the share panel');
  }
}

/// How far making the picture got, with Cancel.
class ShotProgressSheet extends StatelessWidget {
  final ShotProgress progress;
  const ShotProgressSheet({super.key, required this.progress});

  @override
  Widget build(BuildContext context) => GlassSheet(children: [
        ...sheetTitle('Making the picture', 'Every message loaded on this screen, as one image.'),
        const SizedBox(height: 18),
        ListenableBuilder(
          listenable: progress,
          builder: (context, _) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(99),
              child: Container(
                key: const ValueKey('shot-progress'),
                height: 8,
                color: const Color(0x26FFFFFF),
                alignment: Alignment.centerLeft,
                child: FractionallySizedBox(
                  widthFactor: progress.fraction.clamp(0.02, 1.0),
                  child: Container(color: G.glow),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text('${(progress.fraction * 100).round()}%', style: gSans(13, FontWeight.w600, color: G.muted)),
          ]),
        ),
        const SizedBox(height: 16),
        GlassButton(
            key: const ValueKey('shot-cancel'),
            label: 'Cancel',
            onTap: () {
              progress.cancel();
              Navigator.of(context).pop();
            }),
      ]);
}
