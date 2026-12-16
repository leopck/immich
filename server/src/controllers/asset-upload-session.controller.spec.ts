import request from 'supertest';
import { AssetUploadSessionController } from 'src/controllers/asset-upload-session.controller.js';
import { AssetController } from 'src/controllers/asset.controller.js';
import { controllers } from 'src/controllers/index.js';
import { AssetMediaStatus } from 'src/dtos/asset-media-response.dto.js';
import { AssetUploadSessionStatus } from 'src/enum.js';
import { LoggingRepository } from 'src/repositories/logging.repository.js';
import { AssetUploadSessionService, UploadOffsetConflictException } from 'src/services/asset-upload-session.service.js';
import { factory } from 'test/small.factory.js';
import { ControllerContext, automock, controllerSetup, mockBaseService } from 'test/utils.js';

const sessionId = factory.uuid();
const assetId = factory.uuid();
const checksum = 'a94a8fe5ccb19ba61c4c0873d391e987982fbbd3';
const createDto = {
  filename: 'photo.jpg',
  fileSize: 5,
  checksum,
  fileCreatedAt: '2026-01-01T00:00:00Z',
  fileModifiedAt: '2026-01-02T00:00:00Z',
  isFavorite: true,
  duration: 0,
  metadata: [{ key: 'mobileApp', value: { iCloudId: 'photo' } }],
};
const session = {
  sessionId,
  chunkSize: 1024,
  offset: 2,
  status: AssetUploadSessionStatus.Active,
};

describe(AssetUploadSessionController.name, () => {
  let ctx: ControllerContext;
  const service = mockBaseService(AssetUploadSessionService);

  beforeAll(async () => {
    ctx = await controllerSetup(AssetUploadSessionController, [
      { provide: LoggingRepository, useValue: automock(LoggingRepository, { strict: false }) },
      { provide: AssetUploadSessionService, useValue: service },
    ]);
    return () => ctx.close();
  });

  beforeEach(() => {
    service.resetAllMocks();
    service.create.mockResolvedValue({ created: true, response: session });
    service.recoverByChecksum.mockResolvedValue(session);
    service.recover.mockResolvedValue(session);
    service.inspect.mockResolvedValue({ session, fileSize: 5 });
    service.append.mockResolvedValue({ offset: 5 });
    ctx.reset();
  });

  describe('POST /assets/upload-session', () => {
    it('creates a session and maps creation metadata', async () => {
      const response = await request(ctx.getHttpServer()).post('/assets/upload-session').send(createDto);

      expect(response.status).toBe(201);
      expect(response.body).toEqual(session);
      expect(response.headers['cache-control']).toBe('no-store');
      expect(service.create).toHaveBeenCalledWith(
        undefined,
        expect.objectContaining({
          fileSize: 5,
          fileCreatedAt: new Date(createDto.fileCreatedAt),
          fileModifiedAt: new Date(createDto.fileModifiedAt),
          isFavorite: true,
        }),
      );
    });

    it('returns 200 when recovering a session', async () => {
      service.create.mockResolvedValue({ created: false, response: session });
      const response = await request(ctx.getHttpServer()).post('/assets/upload-session').send(createDto);
      expect(response.status).toBe(200);
    });

    it('returns 200 for a duplicate without a session ID', async () => {
      service.create.mockResolvedValue({
        created: false,
        response: {
          chunkSize: 1024,
          offset: 5,
          status: AssetUploadSessionStatus.Duplicate,
          assetId,
        },
      });
      const response = await request(ctx.getHttpServer()).post('/assets/upload-session').send(createDto);
      expect(response.status).toBe(200);
      expect(response.body).toEqual({
        chunkSize: 1024,
        offset: 5,
        status: 'duplicate',
        assetId,
      });
    });

    it.each([
      ['uppercase checksum', { checksum: checksum.toUpperCase() }],
      ['short checksum', { checksum: 'abc' }],
      ['trailing newline checksum', { checksum: `${checksum}\n` }],
      ['zero file size', { fileSize: 0 }],
      ['fractional file size', { fileSize: 1.5 }],
      ['missing creation date', { fileCreatedAt: undefined }],
      ['string favorite', { isFavorite: 'true' }],
    ])('rejects %s', async (_name, change) => {
      const response = await request(ctx.getHttpServer())
        .post('/assets/upload-session')
        .send({ ...createDto, ...change });
      expect(response.status).toBe(400);
      expect(service.create).not.toHaveBeenCalled();
    });
  });

  describe('recovery and inspection', () => {
    it('recovers by owner and checksum', async () => {
      const response = await request(ctx.getHttpServer()).get(`/assets/upload-session?checksum=${checksum}`);
      expect(response.status).toBe(200);
      expect(response.body).toEqual(session);
      expect(service.recoverByChecksum).toHaveBeenCalledWith(undefined, { checksum });
    });

    it('rejects an invalid recovery checksum', async () => {
      const response = await request(ctx.getHttpServer()).get('/assets/upload-session?checksum=ABC');
      expect(response.status).toBe(400);
      expect(service.recoverByChecksum).not.toHaveBeenCalled();
    });

    it('recovers by session ID', async () => {
      const response = await request(ctx.getHttpServer()).get(`/assets/upload-session/${sessionId}`);
      expect(response.status).toBe(200);
      expect(service.recover).toHaveBeenCalledWith(undefined, sessionId);
    });

    it('returns authoritative inspection headers', async () => {
      const response = await request(ctx.getHttpServer()).head(`/assets/upload-session/${sessionId}`);
      expect(response.status).toBe(204);
      expect(response.headers['upload-offset']).toBe('2');
      expect(response.headers['upload-length']).toBe('5');
      expect(response.headers['upload-limit']).toBe('max-append-size=1024');
      expect(response.headers['cache-control']).toBe('no-store');
      expect(service.inspect).toHaveBeenCalledWith(undefined, sessionId);
    });
  });

  describe('PATCH /assets/upload-session/:sessionId', () => {
    it('streams an intermediate chunk and returns 204', async () => {
      const response = await request(ctx.getHttpServer())
        .patch(`/assets/upload-session/${sessionId}`)
        .set('Content-Type', 'application/offset+octet-stream')
        .set('Upload-Offset', '2')
        .send(Buffer.from('cde'));
      expect(response.status).toBe(204);
      expect(response.headers['upload-offset']).toBe('5');
      expect(service.append).toHaveBeenCalledWith(
        undefined,
        expect.objectContaining({
          sessionId,
          offset: '2',
          contentLength: '3',
          stream: expect.anything(),
        }),
      );
    });

    it('returns a completed asset on the final chunk', async () => {
      service.append.mockResolvedValue({ offset: 5, asset: { id: assetId, status: AssetMediaStatus.CREATED } });
      const response = await request(ctx.getHttpServer())
        .patch(`/assets/upload-session/${sessionId}`)
        .set('Content-Type', 'application/offset+octet-stream')
        .set('Upload-Offset', '2')
        .send(Buffer.from('cde'));
      expect(response.status).toBe(200);
      expect(response.body).toEqual({ id: assetId, status: 'created' });
    });

    it('returns 409 and the authoritative offset on a mismatch', async () => {
      service.append.mockRejectedValue(new UploadOffsetConflictException(7));
      const response = await request(ctx.getHttpServer())
        .patch(`/assets/upload-session/${sessionId}`)
        .set('Content-Type', 'application/offset+octet-stream')
        .set('Upload-Offset', '9')
        .send(Buffer.from('data'));
      expect(response.status).toBe(409);
      expect(response.headers['upload-offset']).toBe('7');
    });

    it('rejects multipart and JSON request bodies', async () => {
      const multipart = await request(ctx.getHttpServer())
        .patch(`/assets/upload-session/${sessionId}`)
        .set('Upload-Offset', '2')
        .field('ignored', 'value');
      expect(multipart.status).toBe(415);

      const json = await request(ctx.getHttpServer())
        .patch(`/assets/upload-session/${sessionId}`)
        .set('Upload-Offset', '2')
        .send({ ignored: true });
      expect(json.status).toBe(415);

      expect(service.append).not.toHaveBeenCalled();
    });
  });

  it('registers checksum recovery before the generic asset ID route', () => {
    expect(controllers.indexOf(AssetUploadSessionController)).toBeLessThan(controllers.indexOf(AssetController));
  });

  it('cancels only the requested scoped session', async () => {
    const response = await request(ctx.getHttpServer()).delete(`/assets/upload-session/${sessionId}`);
    expect(response.status).toBe(204);
    expect(service.cancel).toHaveBeenCalledWith(undefined, sessionId);
  });
});
