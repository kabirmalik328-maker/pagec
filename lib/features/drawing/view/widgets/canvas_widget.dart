import 'dart:math' as math;

import 'package:asmr_coloring_app/features/sound/services/sound_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../../levels/model/level_model.dart';
import '../../../skins/model/skin_model.dart';
import '../../../skins/viewmodel/skins_viewmodel.dart';
import '../../viewmodel/drawing_viewmodel.dart';

// ─────────────────────────────────────────────────────────────
// CanvasWidget
// ─────────────────────────────────────────────────────────────
class CanvasWidget extends StatefulWidget {
  const CanvasWidget({
    super.key,
    required this.level,
    this.guideAsset,
    required this.filledRegions,
    required this.onFill,
    this.onOutlinesCompleted,
  });

  final LevelModel level;
  final String? guideAsset;
  final Map<String, Color> filledRegions;
  final void Function(String regionId) onFill;
  final VoidCallback? onOutlinesCompleted;

  @override
  State<CanvasWidget> createState() => _CanvasWidgetState();
}

class _CanvasWidgetState extends State<CanvasWidget>
    with TickerProviderStateMixin {
  // ── Marker tracking ──────────────────────────────────────
  Offset? _dragPosition;
  bool _hasInteracted = false;

  // ── Fill animation ────────────────────────────────────────
  late AnimationController _fillAnimationController;
  String? _activeRegionId;
  Color? _activeRegionOriginalColor;

  // ── Tracing state ─────────────────────────────────────────
  // regionId → fraction of outline traced [0..1]
  final Map<String, double> _outlineProgress = {};
  // Regions whose outline is fully traced → fill is unlocked
  final Set<String> _outlineUnlocked = {};
  // regionId → fraction of interior scribbled [0..1]
  final Map<String, double> _fillProgress = {};
  // Cheap deduplication — gridded visited cells per region
  final Map<String, Set<String>> _visitedCells = {};
  // Pre-sampled outline points cache — computed once per region per level
  final Map<String, List<Offset>> _outlinePointsCache = {};
  // Track the actual path the user is drawing during the outline phase
  final Map<String, Path> _tracedOutlinePaths = {};

  // Grid cell size for tracing deduplication (logical pixels)
  static const double _cellSize = 14.0;

  // BUG FIX: Use actual path metric length, not bounding box perimeter.
  // Old code used 2*(w+h) which is wrong for complex SVG paths.
  int _getOutlineCellsNeeded(Path path) {
    double totalLen = 0;
    for (final m in path.computeMetrics()) {
      totalLen += m.length;
    }
    final cells = (totalLen * 0.55) / _cellSize;
    return cells.clamp(12.0, 200.0).toInt();
  }

  // BUG FIX: Sample actual interior grid instead of using bounding box area.
  // Old code used boundingBox*0.45 which is inaccurate for concave shapes.
  int _getFillCellsNeeded(Path path) {
    final bounds = path.getBounds();
    int insideCount = 0;
    for (double x = bounds.left; x < bounds.right; x += _cellSize) {
      for (double y = bounds.top; y < bounds.bottom; y += _cellSize) {
        if (path.contains(Offset(x + _cellSize / 2, y + _cellSize / 2))) {
          insideCount++;
        }
      }
    }
    // Lowered to 0.50 to make it very easy to complete.
    return (insideCount * 0.50).clamp(10.0, 300.0).toInt();
  }

  // Track the actual path the user is drawing during the fill phase
  final Map<String, Path> _scribblePaths = {};

  // ── Appreciation overlay ──────────────────────────────────
  bool _showAppreciation = false;
  String _appreciationText = '🌟 Great Job!';
  late AnimationController _appreciationController;
  late Animation<double> _appreciationScale;
  late Animation<Offset> _appreciationOffset;

  // ── Tap scale on marker ───────────────────────────────────
  late AnimationController _tapScaleController;

  static const List<String> _appreciationMessages = [
    '🌟 Great Job!',
    '🎉 Awesome!',
    '🔥 Super!',
    '🦄 Brilliant!',
    '👏 Well Done!',
    '🎨 Perfect!',
  ];

  @override
  void initState() {
    super.initState();
    _fillAnimationController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 350),
    );
    _appreciationController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 600),
    );
    _appreciationScale = CurvedAnimation(
      parent: _appreciationController,
      curve: Curves.elasticOut,
    );
    _appreciationOffset = Tween<Offset>(
      begin: const Offset(0.0, 1.5), // Start below the bottom edge
      end: const Offset(0.0, 0.0), // Stop exactly at the bottom edge
    ).animate(CurvedAnimation(
      parent: _appreciationController,
      curve: Curves.easeOutBack,
    ));
    _tapScaleController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 100),
      lowerBound: 1.0,
      upperBound: 1.12,
    );
  }

  @override
  void didUpdateWidget(CanvasWidget oldWidget) {
    super.didUpdateWidget(oldWidget);

    // BUG FIX: Invalidate all tracing caches when the level changes.
    if (oldWidget.level.id != widget.level.id) {
      _outlinePointsCache.clear();
      _outlineProgress.clear();
      _outlineUnlocked.clear();
      _fillProgress.clear();
      _visitedCells.clear();
      _scribblePaths.clear();
      _tracedOutlinePaths.clear();
    }

    if (oldWidget.filledRegions != widget.filledRegions) {
      for (final entry in widget.filledRegions.entries) {
        if (oldWidget.filledRegions[entry.key] != entry.value) {
          setState(() {
            _activeRegionId = entry.key;
            _activeRegionOriginalColor =
                oldWidget.filledRegions[entry.key] ?? const Color(0x00FFFFFF);
          });
          _fillAnimationController.forward(from: 0.0);
          break;
        }
      }
    }
  }

  @override
  void dispose() {
    _fillAnimationController.dispose();
    _appreciationController.dispose();
    _tapScaleController.dispose();
    super.dispose();
  }

  // ── Coordinate helper ─────────────────────────────────────
  Offset _toLocal(Offset raw, Size canvasSize, BoxConstraints c) {
    final dim = math.min(c.maxWidth, c.maxHeight);
    return Offset(
        raw.dx - (c.maxWidth - dim) / 2, raw.dy - (c.maxHeight - dim) / 2);
  }

  String _cellKey(Offset p) {
    final gx = (p.dx / _cellSize).floor();
    final gy = (p.dy / _cellSize).floor();
    return '$gx,$gy';
  }

  // ── Pre-sample outline points (called once per region, cached) ─
  List<Offset> _getOutlinePoints(String regionId, Path path) {
    return _outlinePointsCache.putIfAbsent(regionId, () {
      final pts = <Offset>[];
      for (final m in path.computeMetrics()) {
        for (double t = 0; t < m.length; t += 3.0) {
          final tan = m.getTangentForOffset(t);
          if (tan != null) pts.add(tan.position);
        }
      }
      return pts;
    });
  }

  // BUG FIX: Use cached points instead of re-sampling every frame (O(n) → O(1) lookup).
  bool _isNearOutline(String regionId, Path path, Offset point,
      {double threshold = 18.0}) {
    final pts = _getOutlinePoints(regionId, path);
    for (final p in pts) {
      if ((p - point).distance <= threshold) return true;
    }
    return false;
  }

  // ── Main tracing logic ────────────────────────────────────
  void _handleTrace(Offset local, Size canvasSize, Color selectedColor,
      String? selectedColorId) {
    bool changed = false;

    for (final region in widget.level.regions) {
      if (widget.filledRegions.containsKey(region.id)) continue;

      // STRICT COLOR MATCH RULE: Only allow tracing if the selected color matches the region's target color
      final targetColorId = widget.level.getTargetColorIdForRegion(region.id);
      if (targetColorId != null && selectedColorId != targetColorId) {
        continue;
      }

      final path = region.toPath(canvasSize);
      final cell = _cellKey(local);
      _visitedCells.putIfAbsent(region.id, () => {});

      if (!_outlineUnlocked.contains(region.id)) {
        // ── Step 1: Trace the outline ─────────────────────
        // BUG FIX: Pass region.id so cached points are used.
        if (_isNearOutline(region.id, path, local)) {
          // Track the traced outline path
          if (!_tracedOutlinePaths.containsKey(region.id)) {
            _tracedOutlinePaths[region.id] = Path()..moveTo(local.dx, local.dy);
          } else {
            _tracedOutlinePaths[region.id]!.lineTo(local.dx, local.dy);
          }

          if (_visitedCells[region.id]!.add(cell)) {
            final visited = _visitedCells[region.id]!.length;
            final needed = _getOutlineCellsNeeded(path);
            _outlineProgress[region.id] = (visited / needed).clamp(0.0, 1.0);

            if (visited >= needed) {
              _outlineUnlocked.add(region.id);
              // Reset cells for fill phase
              _visitedCells[region.id]!.clear();
              _tracedOutlinePaths.remove(region.id); // clear when done tracing
              context.read<SoundService>().playBrushFeedback();

              // Check if all outlines are completed
              if (_outlineUnlocked.length == widget.level.regions.length) {
                _triggerAppreciation(Colors.black);
                widget.onOutlinesCompleted?.call();
              }
            }
            changed = true;
          }
        }
      } else {
        // ── Step 2: Scribble inside to fill ──────────────
        if (path.contains(local)) {
          // Track the exact scribble path
          if (!_scribblePaths.containsKey(region.id)) {
            _scribblePaths[region.id] = Path()..moveTo(local.dx, local.dy);
          } else {
            _scribblePaths[region.id]!.lineTo(local.dx, local.dy);
          }

          if (_visitedCells[region.id]!.add(cell)) {
            final visited = _visitedCells[region.id]!.length;
            final needed = _getFillCellsNeeded(path);
            _fillProgress[region.id] = (visited / needed).clamp(0.0, 1.0);

            if (visited >= needed) {
              // Complete — trigger actual fill
              _fillProgress.remove(region.id);
              _visitedCells.remove(region.id);
              _outlineUnlocked.remove(region.id);
              _outlineProgress.remove(region.id);
              _scribblePaths.remove(region.id); // clear scribble path
              widget.onFill(region.id);
              _triggerAppreciation(selectedColor);
            }
            changed = true;
          } else {
            // Even if no new cell visited, we added a point to the path, so repaint
            changed = true;
          }
        }
      }
    }

    if (changed) setState(() {});
  }

  void _triggerAppreciation(Color color) {
    final msg = _appreciationMessages[
        math.Random().nextInt(_appreciationMessages.length)];
    setState(() {
      _showAppreciation = true;
      _appreciationText = msg;
    });
    _appreciationController.forward(from: 0.0);
    context.read<SoundService>().playCompletionFeedback();
    Future.delayed(const Duration(milliseconds: 1600), () {
      if (!mounted) return;
      _appreciationController.reverse().then((_) {
        if (mounted) setState(() => _showAppreciation = false);
      });
    });
  }

  // ── Gesture handlers ──────────────────────────────────────
  void _onPanStart(Offset local, Size canvasSize, Color selectedColor,
      String? selectedColorId) {
    final clampedLocal = Offset(
      local.dx.clamp(0.0, canvasSize.width),
      local.dy.clamp(0.0, canvasSize.height),
    );
    _dragPosition = clampedLocal;
    _hasInteracted = true;
    _tapScaleController.forward().then((_) => _tapScaleController.reverse());

    // When a new pan starts, we want to reset the scribble path's starting point
    // so it doesn't draw a straight line from the last lift point.
    for (var region in widget.level.regions) {
      if (_scribblePaths.containsKey(region.id)) {
        _scribblePaths[region.id]!.moveTo(clampedLocal.dx, clampedLocal.dy);
      }
      if (_tracedOutlinePaths.containsKey(region.id)) {
        _tracedOutlinePaths[region.id]!.moveTo(clampedLocal.dx, clampedLocal.dy);
      }
    }

    _handleTrace(clampedLocal, canvasSize, selectedColor, selectedColorId);
    setState(() {});
  }

  void _onPanUpdate(Offset local, Size canvasSize, Color selectedColor,
      String? selectedColorId) {
    final clampedLocal = Offset(
      local.dx.clamp(0.0, canvasSize.width),
      local.dy.clamp(0.0, canvasSize.height),
    );
    _dragPosition = clampedLocal;
    _handleTrace(clampedLocal, canvasSize, selectedColor, selectedColorId);
    setState(() {});
  }

  // ── Build ─────────────────────────────────────────────────
  @override
  Widget build(BuildContext context) {
    return Consumer2<SkinsViewModel, DrawingViewModel>(
      builder: (context, skinsVm, drawingVm, _) {
        final selectedColor =
            drawingVm.selectedColor?.color ?? Colors.deepPurple;
        final selectedColorId = drawingVm.selectedColor?.id;
        final skin = skinsVm.selectedSkin;

        return LayoutBuilder(builder: (context, constraints) {
          final dim = math.min(constraints.maxWidth, constraints.maxHeight);
          final canvasSize = Size.square(dim);

          return GestureDetector(
            behavior: HitTestBehavior.translucent,
            onPanStart: (d) => _onPanStart(
                _toLocal(d.localPosition, canvasSize, constraints),
                canvasSize,
                selectedColor,
                selectedColorId),
            onPanUpdate: (d) => _onPanUpdate(
                _toLocal(d.localPosition, canvasSize, constraints),
                canvasSize,
                selectedColor,
                selectedColorId),
            onPanEnd: (_) {},
            onPanCancel: () {},
            onTapDown: (d) {
              setState(() {
                _dragPosition =
                    _toLocal(d.localPosition, canvasSize, constraints);
                _hasInteracted = true;
              });
            },
            onTapUp: (d) {
              _tapScaleController
                  .forward()
                  .then((_) => _tapScaleController.reverse());
              // We removed tap-to-fill, user must trace to fill.
            },
            child: Center(
              child: Container(
                width: dim,
                height: dim,
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(26),
                  border: Border.all(
                      color: Colors.black.withValues(alpha: 0.08), width: 2),
                  boxShadow: [
                    BoxShadow(
                        color: Colors.black.withValues(alpha: 0.12),
                        blurRadius: 24,
                        offset: const Offset(0, 12)),
                    BoxShadow(
                        color: Colors.black.withValues(alpha: 0.05),
                        blurRadius: 4,
                        offset: const Offset(0, 2)),
                  ],
                ),
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    // ── Canvas ────────────────────────────
                    ClipRRect(
                      borderRadius: BorderRadius.circular(26),
                      child: AnimatedBuilder(
                        animation: _fillAnimationController,
                        builder: (context, _) {
                          return CustomPaint(
                            painter: AdvancedCanvasPainter(
                              level: widget.level,
                              filledRegions: widget.filledRegions,
                              activeRegionId: _activeRegionId,
                              activeRegionOriginalColor:
                                  _activeRegionOriginalColor,
                              animationValue: _fillAnimationController.value,
                              outlineUnlocked: _outlineUnlocked,
                              outlineProgress: _outlineProgress,
                              fillProgress: _fillProgress,
                              scribblePaths: _scribblePaths,
                              tracedOutlinePaths: _tracedOutlinePaths,
                            ),
                            size: canvasSize,
                          );
                        },
                      ),
                    ),

                    // ── Appreciation ──────────────────────
                    if (_showAppreciation)
                      Align(
                        alignment: Alignment.bottomCenter,
                        child: SlideTransition(
                          position: _appreciationOffset,
                          child: ScaleTransition(
                            scale: _appreciationScale,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 24, vertical: 14),
                              decoration: BoxDecoration(
                                color: Colors.white,
                                borderRadius: BorderRadius.circular(20),
                                boxShadow: [
                                  BoxShadow(
                                    color: selectedColor.withValues(alpha: 0.4),
                                    blurRadius: 28,
                                    spreadRadius: 2,
                                  ),
                                ],
                                border: Border.all(
                                    color: selectedColor.withValues(alpha: 0.7),
                                    width: 2.5),
                              ),
                              child: Text(
                                _appreciationText,
                                style: const TextStyle(
                                  fontSize: 28,
                                  fontWeight: FontWeight.bold,
                                  color: Color(0xFF333333),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),

                    // ── Marker (body + colored nib) ───────
                    _buildMarker(skin, selectedColor, dim),
                  ],
                ),
              ),
            ),
          );
        });
      },
    );
  }

  Widget _buildMarker(SkinModel skin, Color selectedColor, double dim) {
    final double defaultLeft = dim - 120;
    final double defaultTop = dim - 120;

    final double left = _hasInteracted && _dragPosition != null
        ? _dragPosition!.dx - 10
        : defaultLeft;
    final double top = _hasInteracted && _dragPosition != null
        ? _dragPosition!.dy - 120
        : defaultTop;

    return AnimatedPositioned(
      duration: const Duration(milliseconds: 60),
      curve: Curves.easeOutQuad,
      left: left,
      top: top,
      child: IgnorePointer(
        child: AnimatedBuilder(
          animation: _tapScaleController,
          builder: (context, child) => Transform.scale(
            scale: _tapScaleController.value,
            alignment: Alignment.bottomCenter,
            child: child,
          ),
          child: SizedBox(
            width: 180,
            height: 180,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                // ── Marker body (original PNG) ─────────
                if (skin.image != null)
                  Image.asset(
                    skin.image!,
                    width: 180,
                    height: 180,
                    fit: BoxFit.contain,
                    errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                  ),

                // ── Nib color overlay ──────────────────
                // The nib is at the bottom-tip of the marker image.
                // We paint a small colored circle at nib position.
                Positioned(
                  bottom: 2,
                  left: 0,
                  right: 0,
                  child: Center(
                    child: CustomPaint(
                      painter: _NibPainter(color: selectedColor),
                      size: const Size(18, 20),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────
// Nib Painter — small teardrop shaped nib at marker tip
// ─────────────────────────────────────────────────────────────
class _NibPainter extends CustomPainter {
  _NibPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.5);

    final path = Path()
      ..moveTo(size.width / 2, size.height)
      ..cubicTo(0, size.height * 0.6, 0, 0, size.width / 2, 0)
      ..cubicTo(size.width, 0, size.width, size.height * 0.6, size.width / 2,
          size.height)
      ..close();

    canvas.drawPath(path, paint);

    // Tiny glint
    final glint = Paint()
      ..color = Colors.white.withValues(alpha: 0.5)
      ..style = PaintingStyle.fill;
    canvas.drawOval(
        Rect.fromCenter(
            center: Offset(size.width * 0.35, size.height * 0.22),
            width: 3,
            height: 4),
        glint);
  }

  @override
  bool shouldRepaint(_NibPainter old) => old.color != color;
}

// ─────────────────────────────────────────────────────────────
// AdvancedCanvasPainter
// ─────────────────────────────────────────────────────────────
class AdvancedCanvasPainter extends CustomPainter {
  AdvancedCanvasPainter({
    required this.level,
    required this.filledRegions,
    this.activeRegionId,
    this.activeRegionOriginalColor,
    this.animationValue = 1.0,
    required this.outlineUnlocked,
    required this.outlineProgress,
    required this.fillProgress,
    required this.scribblePaths,
    required this.tracedOutlinePaths,
  });

  final LevelModel level;
  final Map<String, Color> filledRegions;
  final String? activeRegionId;
  final Color? activeRegionOriginalColor;
  final double animationValue;
  final Set<String> outlineUnlocked;
  final Map<String, double> outlineProgress;
  final Map<String, double> fillProgress;
  final Map<String, Path> scribblePaths;
  final Map<String, Path> tracedOutlinePaths;

  @override
  void paint(Canvas canvas, Size size) {
    // Background
    canvas.drawRect(
        Offset.zero & size, Paint()..color = const Color(0xFFFFFEFB));

    final guideOutline = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = size.shortestSide * 0.01
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..color = const Color(0xFFCCCCCC);

    final solidOutline = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = size.shortestSide * 0.013
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..color = Colors.black26;

    for (final region in level.regions) {
      final path = region.toPath(size);
      final fillColor = filledRegions[region.id];
      final isFilled = fillColor != null;
      final progress = outlineProgress[region.id] ?? 0.0;
      final isUnlocked = outlineUnlocked.contains(region.id);
      final scribbleProgress = fillProgress[region.id] ?? 0.0;

      // ── Shadow for filled regions ─────────────────────────
      if (isFilled) {
        canvas.drawShadow(path, Colors.black, 3, true);
      }

      // ── Fill layer ────────────────────────────────────────
      if (isFilled) {
        final p = Paint()
          ..style = PaintingStyle.fill
          ..isAntiAlias = true;

        if (region.id == activeRegionId) {
          final from = activeRegionOriginalColor ?? const Color(0x00FFFFFF);
          p.color = Color.lerp(from, fillColor, animationValue)!;
        } else {
          p.color = fillColor;
        }

        p.shader = LinearGradient(
          colors: [p.color.withValues(alpha: 0.82), p.color],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ).createShader(path.getBounds());

        canvas.drawPath(path, p);
      } else if (isUnlocked && scribbleProgress > 0) {
        // Scribble fill in progress
        final scribblePath = scribblePaths[region.id];
        if (scribblePath != null) {
          canvas.save();
          // Clip the drawing to the exact bounds of the region
          canvas.clipPath(path);

          canvas.drawPath(
            scribblePath,
            Paint()
              ..style = PaintingStyle.stroke
              ..strokeCap = StrokeCap.round
              ..strokeJoin = StrokeJoin.round
              ..strokeWidth = size.shortestSide * 0.12 // very thick marker
              ..color = level.getTargetColorForRegion(region.id)
              ..isAntiAlias = true,
          );
          canvas.restore();
        }
      } else {
        // Unfilled background — transparent
        canvas.drawPath(
          path,
          Paint()
            ..style = PaintingStyle.fill
            ..color = const Color(0x00FFFFFF),
        );
      }

      // ── Outline layer ─────────────────────────────────────
      if (isFilled) {
        canvas.drawPath(path, solidOutline);
      } else if (isUnlocked) {
        // Outline fully traced — draw solid selected-color outline
        canvas.drawPath(
          path,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = size.shortestSide * 0.015
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round
            ..color = level.getTargetColorForRegion(region.id)
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2),
        );
      } else if (progress > 0) {
        // Partially traced — show the ACTUAL path traced by the user in BLACK
        final tracePath = tracedOutlinePaths[region.id];
        if (tracePath != null) {
          canvas.drawPath(
            tracePath,
            Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = size.shortestSide * 0.018
              ..strokeCap = StrokeCap.round
              ..strokeJoin = StrokeJoin.round
              ..color = Colors.black
              ..isAntiAlias = true,
          );
        }
        _drawDashedPath(canvas, path, guideOutline);
      } else {
        // Not yet touched — dashed grey
        _drawDashedPath(canvas, path, guideOutline);
      }

      // ── Active region highlight ───────────────────────────
      if (region.id == activeRegionId) {
        canvas.drawPath(
          path,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = size.shortestSide * 0.016
            ..color = Colors.orangeAccent
            ..isAntiAlias = true,
        );
      }
    }
  }

  /// Draw only the first [progress] fraction of the path in the tracing color.
  void _drawPartialOutline(
      Canvas canvas, Path path, double progress, Size size, Color color) {
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = size.shortestSide * 0.014
      ..strokeCap = StrokeCap.round
      ..color = color
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.5);

    for (final metric in path.computeMetrics()) {
      final end = metric.length * progress;
      if (end > 0) {
        canvas.drawPath(metric.extractPath(0, end), paint);
      }
    }
  }

  void _drawDashedPath(Canvas canvas, Path source, Paint paint) {
    for (final metric in source.computeMetrics()) {
      double d = 0;
      const double dash = 10;
      const double gap = 7;
      while (d < metric.length) {
        final next = math.min(d + dash, metric.length);
        canvas.drawPath(metric.extractPath(d, next), paint);
        d += dash + gap;
      }
    }
  }

  @override
  bool shouldRepaint(CustomPainter oldDelegate) => true;
}
