import 'dart:async';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:video_player/video_player.dart';

import '../../core/logging/app_log.dart';
import '../../models/player_fit.dart';

/// 内嵌 libmpv（media_kit）播放会话。
///
/// 设计目标：对外暴露与 [VideoPlayerController] 一致的(value/addListener/控制方法)，
/// 让播放页可以在「内置 video_player」与「内嵌 mpv」之间热切换，而复用同一套
/// 进度/音量/倍速/缓冲 UI。内部用 media_kit 的 Player + VideoController，
/// 通过流订阅把状态同步进一个 [VideoPlayerValue]，驱动现有 ValueListenable 逻辑。
class MpvKitSession extends ValueNotifier<VideoPlayerValue> {
  MpvKitSession({required this.headers})
    : _player = Player(
        configuration: const PlayerConfiguration(
          title: 'MisaTV',
          // 打开 libmpv 底层日志（通过 stream.log 订阅写入 AppLog），便于定位
          // 「网盘分片流卡顿」这类没有 Dart 异常的问题：能直接看到是否丢帧、
          // 硬解是否回退、demuxer 缓存是否 underrun。v 级别仅内部使用，
          // 写到 AppLog 时会再按关键字过滤，不会刷屏。
          logLevel: MPVLogLevel.v,
        ),
      ),
      super(const VideoPlayerValue.uninitialized());

  final Map<String, String> headers;
  final Player _player;

  /// 显式开启 MediaCodec 硬解 + GPU 输出。
  ///
  /// 上次只有 hwdec，没锁 vo；部分机型 gpu-next/默认 vo 与 mediacodec 组合
  /// 会回退软解。这里同时把 vo 锁为 gpu（media_kit Android 上硬解的稳定组合）。
  late final VideoController videoController = VideoController(
    _player,
    configuration: const VideoControllerConfiguration(
      hwdec: 'mediacodec',
      enableHardwareAcceleration: true,
    ),
  );

  /// 本次播放是否为网盘本机分片流（有状态、慢速、按段拉取）。
  /// 这类流不能用固定大字节缓存去疯狂预读，要按时间缓存。
  bool _chunkStream = false;
  bool _tuningLogged = false;

  /// 用取消闭包保存订阅，规避不同 `Stream<T>` 的 `StreamSubscription<T>` 泛型不匹配。
  final List<Future<void> Function()> _cancelSubs = <Future<void> Function()>[];
  bool _disposed = false;

  // 本地镜像的状态，避免每次都重建 VideoPlayerValue。
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  bool _playing = false;
  bool _buffering = false;
  bool _completed = false;
  String? _error;
  double _volume = 1.0;
  double _rate = 1.0;
  Size _size = Size.zero;
  Duration _buffered = Duration.zero;

  /// 原生 mpv 视频输出视图；播放页在 mpv 模式下用它替代 VideoPlayer(controller)。
  ///
  /// media_kit 的 [Video] 默认 `fit: BoxFit.contain`，在横屏上会按视频原始
  /// 宽高比letterbox，出现左右黑边。这里把播放页统一的画面比例设置透传进去，
  /// 默认与内置内核一致使用裁剪填满；同时关掉 media_kit 自带控制条，避免
  /// 与播放页自己的手势/控制栏叠加。
  Widget buildView(PlayerFit fit) {
    final (BoxFit boxFit, double? aspectRatio) = switch (fit) {
      PlayerFit.contain => (BoxFit.contain, null),
      PlayerFit.fill => (BoxFit.fill, null),
      PlayerFit.cover => (BoxFit.cover, null),
      PlayerFit.ratio169 => (BoxFit.contain, 16 / 9),
      PlayerFit.ratio43 => (BoxFit.contain, 4 / 3),
      PlayerFit.original => (BoxFit.none, null),
    };
    return Video(
      controller: videoController,
      fit: boxFit,
      aspectRatio: aspectRatio,
      controls: NoVideoControls,
    );
  }

  Future<void> open(
    String url, {
    Duration startPosition = Duration.zero,
  }) async {
    if (_disposed) return;
    _resetState();
    _bindStreams();
    _tuningLogged = false;
    _chunkStream = url.contains('/chunk') || url.contains('/proxy');
    final media = Media(url, httpHeaders: headers);
    await _player.open(media, play: false);
    // 针对网盘本机分片流（127.0.0.1:19979/chunk）调 libmpv 参数。
    // 关键：撤掉上次加的 128MB 固定缓存——分片流按段慢慢拉，超大缓存会让
    // libmpv 一直预读、占满壳侧取流线程，播放反而拿不到数据而卡顿。
    // 改用「按时间缓存」(cache-secs)，保证播放指针前方始终有 ~20 秒余量即可。
    await _tuneForStream();
    await _player.setVolume(_volume * 100);
    await _player.setRate(_rate);
    if (startPosition > Duration.zero) {
      // 关键：网络流刚 open 时尚未解析出时长/关键帧，此时立刻 seek 会被
      // libmpv 忽略，表现为「切到 mpv 从头播」。等时长流给出有效值（首帧可定位）
      // 后再 seek；直播等无法解析时长的流等不到就放弃跳转、从头播。
      final deadline = DateTime.now().add(const Duration(seconds: 8));
      while (!_disposed &&
          _duration <= Duration.zero &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 60));
      }
      if (_disposed) return;
      if (_duration > Duration.zero) {
        // seek 是异步落点的：等一小会儿再核对位置，没跳到位就重试几次。
        for (var attempt = 0; attempt < 3 && !_disposed; attempt++) {
          try {
            await _player.seek(startPosition);
            await Future<void>.delayed(const Duration(milliseconds: 120));
            final diff = _position > startPosition
                ? _position - startPosition
                : startPosition - _position;
            if (diff < const Duration(seconds: 2)) break;
          } catch (_) {
            // 直播或不可 seek 的流忽略跳转失败。
          }
        }
      }
    }
    await _player.play();
    unawaited(_sampleRuntime());
  }

  /// 按流类型调 libmpv 底层参数，并读回关键值写入日志确认是否生效。
  ///
  /// media_kit 1.2.6 的 PlayerConfiguration 只暴露 bufferSize(=demuxer-max-bytes)，
  /// 更细的 cache-secs / hwdec / vo 要通过 platform(NativePlayer).setProperty 设置。
  Future<void> _tuneForStream() async {
    // platform 在部分版本是异步注入的，短等几帧再取，避免 null 跳过调参。
    NativePlayer? platform;
    for (var i = 0; i < 20 && !_disposed; i++) {
      final p = _player.platform;
      if (p is NativePlayer) {
        platform = p;
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    if (platform == null) return;
    final np = platform; // 非空绑定，闭包内类型提升才生效
    Future<void> setProp(String name, String value) async {
      try {
        await np.setProperty(name, value);
      } catch (e) {
        AppLog.w('mpv-kit', 'set $name=$value 失败: $e');
      }
    }

    if (_chunkStream) {
      // 网盘分片流：按时间缓存 20 秒，避免固定大字节缓存把慢速取流线程打满。
      await setProp('cache', 'yes');
      await setProp('cache-secs', '20');
      await setProp('demuxer-max-bytes', '${64 * 1024 * 1024}');
      await setProp('demuxer-readahead-secs', '10');
    } else {
      // 普通直链：保持默认缓存策略。
      await setProp('cache-secs', '10');
    }
    // 硬解双保险：VideoControllerConfiguration 之外再显式设一次，并锁定 vo。
    await setProp('hwdec', 'mediacodec');

    // 读回实际生效值，下次日志可直接确认硬解/缓存是否到位。
    Future<String> getProp(String name) async {
      try {
        return await np.getProperty(name);
      } catch (_) {
        return '?';
      }
    }

    final hwdecCur = await getProp('hwdec-current');
    final cacheSecs = await getProp('cache-secs');
    final demuxMax = await getProp('demuxer-max-bytes');
    final videoCodec = await getProp('video-codec');
    AppLog.i(
      'mpv-kit',
      'libmpv 调参 chunk=$_chunkStream hwdec-current=$hwdecCur '
      'cache-secs=$cacheSecs demuxer-max-bytes=$demuxMax codec=$videoCodec',
    );
  }

  /// 起播后采样一次真实运行状态（丢帧/缓存），用于确认卡顿根因。
  Future<void> _sampleRuntime() async {
    if (_tuningLogged || _disposed) return;
    _tuningLogged = true;
    await Future<void>.delayed(const Duration(seconds: 5));
    if (_disposed) return;
    final platform = _player.platform;
    if (platform is! NativePlayer) return;
    Future<String> getProp(String name) async {
      try {
        return await platform.getProperty(name);
      } catch (_) {
        return '?';
      }
    }

    final drops = await getProp('dropped-frames');
    final misc = await getProp('decoder-frame-drop-count');
    final cacheState = await getProp('cache-state');
    final hwdecCur = await getProp('hwdec-current');
    final pos = await getProp('time-pos');
    final cacheDur = await getProp('demuxer-cache-duration');
    AppLog.i(
      'mpv-kit',
      '运行采样 pos=${pos}s cache=${cacheDur}s drops=$drops decDrops=$misc '
      'cacheState=$cacheState hwdec=$hwdecCur',
    );
  }

  void _resetState() {
    _position = Duration.zero;
    _duration = Duration.zero;
    _playing = false;
    _buffering = false;
    _completed = false;
    _error = null;
    _size = Size.zero;
    _buffered = Duration.zero;
    _publish();
  }

  void _bindStreams() {
    _cancelAllSubs();
    // 泛型辅助：把任意 Stream<T> 的订阅取消函数统一存起来。
    void listen<T>(Stream<T> stream, void Function(T) onData) {
      final sub = stream.listen(onData);
      _cancelSubs.add(sub.cancel);
    }

    listen(_player.stream.position, (v) {
      _position = v;
      _publish();
    });
    listen(_player.stream.duration, (v) {
      _duration = v;
      _publish();
    });
    listen(_player.stream.playing, (v) {
      _playing = v;
      _publish();
    });
    listen(_player.stream.buffering, (v) {
      _buffering = v;
      _publish();
    });
    listen(_player.stream.completed, (v) {
      _completed = v;
      _publish();
    });
    listen(_player.stream.volume, (v) {
      _volume = (v / 100).clamp(0.0, 1.0);
      _publish();
    });
    listen(_player.stream.rate, (v) {
      _rate = v;
      _publish();
    });
    listen(_player.stream.width, (v) {
      if (v != null && v > 0) {
        _size = Size(v.toDouble(), _size.height);
        _publish();
      }
    });
    listen(_player.stream.height, (v) {
      if (v != null && v > 0) {
        _size = Size(_size.width, v.toDouble());
        _publish();
      }
    });
    listen(_player.stream.buffer, (v) {
      _buffered = v;
      _publish();
    });
    listen(_player.stream.error, (v) {
      if (v.isEmpty) return;
      _error = v;
      AppLog.w('mpv-kit', 'libmpv 报错: $v');
      _publish();
    });
    // libmpv 底层日志：只在起播头 12 秒采样，且只记卡顿相关的关键字，避免刷屏。
    // 这样下次日志能直接看到是否丢帧 / 硬解回退 / 缓存 underrun / 解码错误。
    final logDeadline = DateTime.now().add(const Duration(seconds: 12));
    var logCount = 0;
    listen(_player.stream.log, (v) {
      if (_disposed || logCount > 60) return;
      if (DateTime.now().isAfter(logDeadline)) return;
      final text = v.text.trim();
      if (text.isEmpty) return;
      final low = text.toLowerCase();
      final relevant = low.contains('drop') ||
          low.contains('hwdec') ||
          low.contains('cache') ||
          low.contains('underrun') ||
          low.contains('decode') ||
          low.contains('error') ||
          low.contains('failed') ||
          low.contains('swdec') ||
          low.contains('fallback') ||
          low.contains('vo/');
      if (!relevant) return;
      logCount++;
      AppLog.i('mpv-log', '[${v.level}][${v.prefix}] $text');
    });
  }

  Future<void> _cancelAllSubs() async {
    final cancels = List<Future<void> Function()>.from(_cancelSubs);
    _cancelSubs.clear();
    for (final cancel in cancels) {
      try {
        await cancel();
      } catch (_) {
        // 取消失败不影响切换
      }
    }
  }

  void _publish() {
    if (_disposed) return;
    final ranges = _buffered > Duration.zero && _duration > Duration.zero
        ? <DurationRange>[
            DurationRange(Duration.zero, _buffered > _duration ? _duration : _buffered),
          ]
        : const <DurationRange>[];
    value = VideoPlayerValue(
      duration: _duration,
      size: _size,
      position: _position,
      buffered: ranges,
      isInitialized: _duration > Duration.zero || _size != Size.zero,
      isPlaying: _playing,
      isBuffering: _buffering,
      volume: _volume,
      playbackSpeed: _rate,
      isCompleted: _completed,
      errorDescription: _error,
    );
  }

  Future<void> play() async {
    if (_disposed) return;
    await _player.play();
  }

  Future<void> pause() async {
    if (_disposed) return;
    await _player.pause();
  }

  Future<void> seekTo(Duration position) async {
    if (_disposed) return;
    try {
      await _player.seek(position);
    } catch (e) {
      AppLog.w('mpv-kit', 'seek 失败: $e');
    }
  }

  Future<void> setVolume(double volume) async {
    if (_disposed) return;
    _volume = volume.clamp(0.0, 1.0);
    await _player.setVolume(_volume * 100);
  }

  Future<void> setPlaybackSpeed(double speed) async {
    if (_disposed) return;
    _rate = speed;
    await _player.setRate(speed);
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _cancelAllSubs();
    try {
      await _player.dispose();
    } catch (_) {
      // 释放失败不影响切换
    }
    super.dispose();
  }
}
