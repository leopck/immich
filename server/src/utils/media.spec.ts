import { defaults } from 'src/dtos/config.dto.js';
import {
  ColorMatrix,
  ColorPrimaries,
  ColorTransfer,
  DvSignalCompatibility,
  TranscodeHardwareAcceleration,
  TranscodeTarget,
} from 'src/enum.js';
import type { VideoStreamInfo } from 'src/types.js';
import { QsvThumbnailConfig, ThumbnailConfig, VaapiThumbnailConfig } from 'src/utils/media.js';

const baseVideoStream: VideoStreamInfo = {
  index: 0,
  height: 2160,
  width: 3840,
  rotation: 0,
  codecName: 'h264',
  profile: null,
  level: 51,
  frameCount: 300,
  frameRate: 30,
  timeBase: 30_000,
  timeBaseNum: 1001,
  bitrate: 20_000_000,
  pixelFormat: 'yuv420p',
  colorPrimaries: ColorPrimaries.Bt709,
  colorMatrix: ColorMatrix.Bt709,
  colorTransfer: ColorTransfer.Bt709,
  dvProfile: null,
  dvLevel: null,
  dvBlSignalCompatibilityId: null,
};

const driInterfaces = { dri: ['card0', 'renderD128'], mali: false };

describe('ThumbnailConfig Intel GPU post-processing', () => {
  it('uses QSV hardware decode and VPP scaling/colorspace conversion for 4K SDR video', () => {
    const config = { ...defaults.ffmpeg, accel: TranscodeHardwareAcceleration.Qsv, accelDecode: true };
    const thumbnailConfig = ThumbnailConfig.forVideo(config, {
      interfaces: driInterfaces,
      previewSize: 1440,
      videoStream: baseVideoStream,
    });

    expect(thumbnailConfig).toBeInstanceOf(QsvThumbnailConfig);
    const command = thumbnailConfig.getCommand(TranscodeTarget.Video, baseVideoStream);
    expect(command.inputOptions).toEqual([
      '-hwaccel',
      'qsv',
      '-hwaccel_output_format',
      'qsv',
      '-async_depth',
      '4',
      '-display_rotation',
      '0',
      '-qsv_device',
      '/dev/dri/renderD128',
      '-threads',
      '1',
      '-skip_frame',
      'nointra',
    ]);
    expect(command.outputOptions).toEqual(
      expect.arrayContaining([
        '-frames:v',
        '1',
        '-c:v',
        'png',
        '-compression_level',
        '0',
        '-f',
        'image2pipe',
        '-vf',
        'vpp_qsv=w=2560:h=1440:scale_mode=hq:format=bgra:out_range=pc,hwdownload,format=bgra',
      ]),
    );
  });

  it('uses VAAPI hardware decode and scale_vaapi for 4K SDR video', () => {
    const config = { ...defaults.ffmpeg, accel: TranscodeHardwareAcceleration.Vaapi, accelDecode: true };
    const thumbnailConfig = ThumbnailConfig.forVideo(config, {
      interfaces: driInterfaces,
      previewSize: 1440,
      videoStream: baseVideoStream,
    });

    expect(thumbnailConfig).toBeInstanceOf(VaapiThumbnailConfig);
    const command = thumbnailConfig.getCommand(TranscodeTarget.Video, baseVideoStream);
    expect(command.inputOptions).toEqual([
      '-hwaccel',
      'vaapi',
      '-hwaccel_output_format',
      'vaapi',
      '-display_rotation',
      '0',
      '-hwaccel_device',
      '/dev/dri/renderD128',
      '-threads',
      '1',
      '-skip_frame',
      'nointra',
    ]);
    expect(command.outputOptions).toEqual(
      expect.arrayContaining([
        '-vf',
        'scale_vaapi=w=2560:h=1440:mode=hq:format=bgra:out_range=pc,hwdownload,format=bgra',
      ]),
    );
  });

  it.each([
    { rotation: -90, dir: 'clock', expectedW: 1440, expectedH: 2560 },
    { rotation: 90, dir: 'cclock', expectedW: 1440, expectedH: 2560 },
    { rotation: 180, dir: 'reversal', expectedW: 2560, expectedH: 1440 },
  ])(
    'rotates on GPU surfaces before scaling for rotation $rotation on QSV and VAAPI',
    ({ rotation, dir, expectedW, expectedH }) => {
      const rotatedStream = { ...baseVideoStream, rotation };

      const qsvCommand = ThumbnailConfig.forVideo(
        { ...defaults.ffmpeg, accel: TranscodeHardwareAcceleration.Qsv, accelDecode: true },
        { interfaces: driInterfaces, previewSize: 1440, videoStream: rotatedStream },
      ).getCommand(TranscodeTarget.Video, rotatedStream);
      expect(qsvCommand.outputOptions).toEqual(
        expect.arrayContaining([
          '-vf',
          `vpp_qsv=transpose=${dir},vpp_qsv=w=${expectedW}:h=${expectedH}:scale_mode=hq:format=bgra:out_range=pc,hwdownload,format=bgra`,
        ]),
      );

      const vaapiCommand = ThumbnailConfig.forVideo(
        { ...defaults.ffmpeg, accel: TranscodeHardwareAcceleration.Vaapi, accelDecode: true },
        { interfaces: driInterfaces, previewSize: 1440, videoStream: rotatedStream },
      ).getCommand(TranscodeTarget.Video, rotatedStream);
      expect(vaapiCommand.outputOptions).toEqual(
        expect.arrayContaining([
          '-vf',
          `transpose_vaapi=dir=${dir},scale_vaapi=w=${expectedW}:h=${expectedH}:mode=hq:format=bgra:out_range=pc,hwdownload,format=bgra`,
        ]),
      );
    },
  );

  it('skips GPU upscaling when video is already smaller than previewSize', () => {
    const smallStream = { ...baseVideoStream, width: 1280, height: 720 };
    const vaapiCommand = ThumbnailConfig.forVideo(
      { ...defaults.ffmpeg, accel: TranscodeHardwareAcceleration.Vaapi, accelDecode: true },
      { interfaces: driInterfaces, previewSize: 1440, videoStream: smallStream },
    ).getCommand(TranscodeTarget.Video, smallStream);

    expect(vaapiCommand.outputOptions).toEqual(
      expect.arrayContaining(['-vf', 'scale_vaapi=mode=hq:format=bgra:out_range=pc,hwdownload,format=bgra']),
    );
  });

  it('omits skip_frame for mpegts and preserves reserved color metadata overrides', () => {
    const reservedStream = {
      ...baseVideoStream,
      codecName: 'hevc',
      colorPrimaries: ColorPrimaries.Reserved,
      colorMatrix: ColorMatrix.Reserved,
      colorTransfer: ColorTransfer.Reserved,
    };
    const command = ThumbnailConfig.forVideo(
      { ...defaults.ffmpeg, accel: TranscodeHardwareAcceleration.Vaapi, accelDecode: true },
      { interfaces: driInterfaces, previewSize: 1440, videoStream: reservedStream },
    ).getCommand(TranscodeTarget.Video, reservedStream, undefined, {
      formatName: 'mpegts',
      formatLongName: 'MPEG-TS',
      duration: 10,
      bitrate: 2_000_000,
      isFragmented: false,
    });

    expect(command.inputOptions).not.toContain('-skip_frame');
    expect(command.inputOptions).toEqual(
      expect.arrayContaining([
        '-bsf:0',
        'hevc_metadata=colour_primaries=1:matrix_coefficients=1:transfer_characteristics=1',
      ]),
    );
  });

  it.each([
    { label: 'PQ HDR', stream: { ...baseVideoStream, colorTransfer: ColorTransfer.Smpte2084 } },
    { label: 'HLG HDR', stream: { ...baseVideoStream, colorTransfer: ColorTransfer.AribStdB67 } },
    {
      label: 'Dolby Vision without base layer',
      stream: { ...baseVideoStream, dvBlSignalCompatibilityId: DvSignalCompatibility.None },
    },
    { label: '10-bit SDR', stream: { ...baseVideoStream, pixelFormat: 'yuv420p10le' } },
    { label: 'unknown color matrix', stream: { ...baseVideoStream, colorMatrix: ColorMatrix.Unknown } },
    {
      label: 'constant-luminance BT.2020',
      stream: { ...baseVideoStream, colorMatrix: ColorMatrix.Bt2020C },
    },
    { label: 'GIF', stream: { ...baseVideoStream, codecName: 'gif' } },
  ])('keeps $label thumbnails on the 16-bit software path', ({ stream }) => {
    const config = { ...defaults.ffmpeg, accel: TranscodeHardwareAcceleration.Qsv, accelDecode: true };
    const thumbnailConfig = ThumbnailConfig.forVideo(config, {
      interfaces: driInterfaces,
      previewSize: 1440,
      videoStream: stream,
    });

    expect(thumbnailConfig.constructor).toBe(ThumbnailConfig);
  });

  it('falls back to software ThumbnailConfig when accelDecode is disabled or no DRI device exists', () => {
    const noDecode = ThumbnailConfig.forVideo(
      { ...defaults.ffmpeg, accel: TranscodeHardwareAcceleration.Qsv, accelDecode: false },
      { interfaces: driInterfaces, previewSize: 1440, videoStream: baseVideoStream },
    );
    expect(noDecode.constructor).toBe(ThumbnailConfig);

    const noDri = ThumbnailConfig.forVideo(
      { ...defaults.ffmpeg, accel: TranscodeHardwareAcceleration.Vaapi, accelDecode: true },
      { interfaces: { dri: [], mali: false }, previewSize: 1440, videoStream: baseVideoStream },
    );
    expect(noDri.constructor).toBe(ThumbnailConfig);

    const missingDevice = ThumbnailConfig.forVideo(
      {
        ...defaults.ffmpeg,
        accel: TranscodeHardwareAcceleration.Vaapi,
        accelDecode: true,
        preferredHwDevice: '/dev/dri/renderD129',
      },
      { interfaces: driInterfaces, previewSize: 1440, videoStream: baseVideoStream },
    );
    expect(missingDevice.constructor).toBe(ThumbnailConfig);
  });
});
