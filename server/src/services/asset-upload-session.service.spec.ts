import { BadRequestException, ConflictException, NotFoundException } from '@nestjs/common';
import type { Kysely } from 'kysely';
import { Stats } from 'node:fs';
import { Readable } from 'node:stream';
import { AssetMediaStatus } from 'src/dtos/asset-media-response.dto.js';
import { AssetUploadSessionCreateDto, AssetUploadSessionEntity } from 'src/dtos/asset-upload-session.dto.js';
import { AuthDto } from 'src/dtos/auth.dto.js';
import { AssetUploadSessionDatabaseStatus, AssetUploadSessionStatus, AssetVisibility, JobStatus } from 'src/enum.js';
import { StorageEmptyStreamError, StorageWriteLimitError } from 'src/repositories/storage.repository.js';
import type { DB } from 'src/schema/index.js';
import { AssetUploadSessionService, UploadOffsetConflictException } from 'src/services/asset-upload-session.service.js';
import { AssetFactory } from 'test/factories/asset.factory.js';
import { AuthFactory } from 'test/factories/auth.factory.js';
import { ServiceMocks, newTestService } from 'test/utils.js';

const sessionId = '00000000-0000-4000-8000-000000000001';
const assetId = '00000000-0000-4000-8000-000000000002';
const checksumText = 'a94a8fe5ccb19ba61c4c0873d391e987982fbbd3';
const checksum = Buffer.from(checksumText, 'hex');
const createdAt = new Date('2026-01-01T00:00:00Z');
const modifiedAt = new Date('2026-01-02T00:00:00Z');
const expiresAt = new Date(Date.now() + 60_000);
const connection = {} as Kysely<DB>;

const createDto = (overrides: Partial<AssetUploadSessionCreateDto> = {}) =>
  ({
    filename: 'photo.jpg',
    fileSize: 5,
    checksum: checksumText,
    fileCreatedAt: createdAt,
    fileModifiedAt: modifiedAt,
    isFavorite: true,
    duration: 12,
    visibility: AssetVisibility.Timeline,
    livePhotoVideoId: assetId,
    metadata: [{ key: 'mobileApp', value: { iCloudId: 'photo' } }],
    ...overrides,
  }) as AssetUploadSessionCreateDto;

const uploadPath = (ownerId: string) =>
  `/data/upload/${ownerId}/${sessionId.slice(0, 2)}/${sessionId.slice(2, 4)}/${sessionId}.jpg`;

const makeSession = (auth: AuthDto, overrides: Partial<AssetUploadSessionEntity> = {}): AssetUploadSessionEntity => ({
  id: sessionId,
  ownerId: auth.user.id,
  sharedLinkId: auth.sharedLink?.id ?? null,
  filename: 'photo.jpg',
  fileSize: 5,
  checksum,
  offset: 2,
  tempPath: `${uploadPath(auth.user.id)}.part`,
  status: AssetUploadSessionDatabaseStatus.Active,
  assetId: null,
  fileCreatedAt: createdAt,
  fileModifiedAt: modifiedAt,
  isFavorite: true,
  duration: 12,
  visibility: AssetVisibility.Timeline,
  livePhotoVideoId: assetId,
  metadata: [{ key: 'mobileApp', value: { iCloudId: 'photo' } }],
  expiresAt,
  createdAt,
  updatedAt: modifiedAt,
  ...overrides,
});

const asStats = (size: number) => ({ size }) as Stats;

describe(AssetUploadSessionService.name, () => {
  let sut: AssetUploadSessionService;
  let mocks: ServiceMocks;
  let auth: AuthDto;

  beforeEach(() => {
    auth = AuthFactory.create();
    ({ sut, mocks } = newTestService(AssetUploadSessionService));
    mocks.assetUploadSession.withLock.mockImplementation((_key, callback) => callback(connection));
    mocks.assetUploadSession.withFinalizationLock.mockImplementation((_key, callback) => callback(connection));
    mocks.assetUploadSession.getExpired.mockResolvedValue([]);
    mocks.assetUploadSession.getPendingBytes.mockResolvedValue(0);
    mocks.assetUploadSession.getOwnerQuota.mockResolvedValue({ quotaSizeInBytes: null, quotaUsageInBytes: 0 });
    mocks.crypto.randomUUID.mockReturnValue(sessionId);
    mocks.storage.checkFileExists.mockResolvedValue(true);
    mocks.storage.truncate.mockResolvedValue();
    mocks.storage.rename.mockResolvedValue();
    mocks.storage.createFile.mockResolvedValue();
    mocks.asset.getByChecksum.mockResolvedValue(undefined);
    mocks.assetUploadSession.getByChecksum.mockResolvedValue(undefined);
    mocks.assetUploadSession.getAssetByChecksum.mockResolvedValue(undefined);
    mocks.assetUploadSession.delete.mockResolvedValue(undefined);
    mocks.storage.unlink.mockResolvedValue();
  });

  const append = (session: AssetUploadSessionEntity, offset: number, body: Buffer) =>
    sut.append(auth, {
      sessionId: session.id,
      offset: String(offset),
      contentLength: String(body.length),
      stream: Readable.from([body]),
    });

  const arrangeAppend = (session: AssetUploadSessionEntity, diskSize = session.offset) => {
    mocks.assetUploadSession.getByOwner.mockResolvedValue(session);
    mocks.storage.stat.mockResolvedValue(asStats(diskSize));
    mocks.storage.appendStream.mockImplementation((_stream, _path, _offset, maximum) =>
      Promise.resolve(Math.min(3, maximum)),
    );
    mocks.assetUploadSession.updateOffset.mockImplementation(
      (_id, _previous, offset, tempPath, _expiresAt, finalizing) =>
        Promise.resolve(
          makeSession(auth, {
            ...session,
            offset,
            tempPath,
            status: finalizing ? AssetUploadSessionDatabaseStatus.Finalizing : AssetUploadSessionDatabaseStatus.Active,
          }),
        ),
    );
  };

  describe('create and recovery', () => {
    it('creates exactly one session and persists all metadata before retaining bytes', async () => {
      mocks.assetUploadSession.create.mockImplementation((input) =>
        Promise.resolve(makeSession(auth, { id: input.id, offset: 0 })),
      );
      const result = await sut.create(auth, createDto());

      expect(result.created).toBe(true);
      expect(result.response).toEqual({
        sessionId,
        chunkSize: 50 * 1024 * 1024,
        offset: 0,
        status: 'active',
        assetId: undefined,
      });
      expect(mocks.assetUploadSession.withLock).toHaveBeenCalledWith(`owner:${auth.user.id}`, expect.any(Function));
      expect(mocks.assetUploadSession.create).toHaveBeenCalledWith(
        expect.objectContaining({
          id: sessionId,
          ownerId: auth.user.id,
          sharedLinkId: null,
          checksum,
          fileCreatedAt: createdAt,
          fileModifiedAt: modifiedAt,
          isFavorite: true,
          duration: 12,
          visibility: AssetVisibility.Timeline,
          livePhotoVideoId: assetId,
          metadata: [{ key: 'mobileApp', value: { iCloudId: 'photo' } }],
          tempPath: `${uploadPath(auth.user.id)}.part`,
        }),
        connection,
      );
      expect(mocks.assetUploadSession.getByChecksum).toHaveBeenCalledWith(auth.user.id, checksum, null, connection);
      expect(mocks.storage.createFile).toHaveBeenCalledWith(`${uploadPath(auth.user.id)}.part`, Buffer.alloc(0));
    });

    it('returns an existing completed asset without creating another session', async () => {
      mocks.asset.getByChecksum.mockResolvedValue(AssetFactory.create({ id: assetId, ownerId: auth.user.id }));
      const dto = createDto({ livePhotoVideoId: undefined });

      const result = await sut.create(auth, dto);

      expect(result).toEqual({
        created: false,
        response: {
          chunkSize: 50 * 1024 * 1024,
          offset: 5,
          status: 'duplicate',
          assetId,
        },
      });
      expect(mocks.assetUploadSession.create).not.toHaveBeenCalled();
      expect(mocks.storage.createFile).not.toHaveBeenCalled();
    });

    it('adds an existing duplicate to an upload-enabled shared link', async () => {
      const sharedAuth = AuthFactory.from().sharedLink({ allowUpload: true }).build();
      mocks.asset.getByChecksum.mockResolvedValue(AssetFactory.create({ id: assetId, ownerId: sharedAuth.user.id }));
      mocks.sharedLink.addAssets.mockResolvedValue([]);
      const result = await sut.create(sharedAuth, createDto());
      expect(result.response.status).toBe(AssetUploadSessionStatus.Duplicate);
      expect(mocks.sharedLink.addAssets).toHaveBeenCalledWith(sharedAuth.sharedLink!.id, [assetId]);
    });

    it('recovers the scoped active session with its persisted offset', async () => {
      const session = makeSession(auth);
      mocks.assetUploadSession.getByChecksum.mockResolvedValue(session);
      mocks.assetUploadSession.getByOwner.mockResolvedValue(session);
      const result = await sut.create(auth, createDto());
      expect(result.created).toBe(false);
      expect(result.response.offset).toBe(2);
      expect(mocks.assetUploadSession.create).not.toHaveBeenCalled();
    });

    it('repairs and finalizes a recovered full session from its .part path', async () => {
      const session = makeSession(auth, { offset: 5 });
      const finalizing = makeSession(auth, {
        offset: 5,
        status: AssetUploadSessionDatabaseStatus.Finalizing,
      });
      const moved = makeSession(auth, {
        offset: 5,
        tempPath: uploadPath(auth.user.id),
        status: AssetUploadSessionDatabaseStatus.Finalizing,
      });
      const completed = makeSession(auth, {
        offset: 5,
        tempPath: uploadPath(auth.user.id),
        status: AssetUploadSessionDatabaseStatus.Completed,
        assetId,
      });
      mocks.assetUploadSession.getByChecksum.mockResolvedValue(session);
      mocks.assetUploadSession.getByOwner
        .mockResolvedValueOnce(session)
        .mockResolvedValueOnce(session)
        .mockResolvedValue(completed);
      mocks.assetUploadSession.claimFinalization.mockResolvedValue(finalizing);
      mocks.assetUploadSession.updatePath.mockResolvedValue(moved);
      mocks.assetUploadSession.complete.mockResolvedValue(completed);
      mocks.storage.sha1.mockResolvedValue(checksum);
      const uploadAsset = vi
        .spyOn(sut, 'uploadAsset')
        .mockResolvedValue({ id: assetId, status: AssetMediaStatus.CREATED });

      const result = await sut.create(auth, createDto());

      expect(mocks.storage.rename).toHaveBeenCalledWith(session.tempPath, uploadPath(auth.user.id));
      expect(mocks.assetUploadSession.updatePath).toHaveBeenCalledWith(sessionId, uploadPath(auth.user.id), connection);
      expect(uploadAsset).toHaveBeenCalledWith(
        auth,
        expect.any(Object),
        expect.objectContaining({ originalPath: uploadPath(auth.user.id) }),
        undefined,
        { deleteFileOnError: false },
      );
      expect(result.response).toEqual(expect.objectContaining({ offset: 5, status: 'completed', assetId }));
    });

    it('rejects attempts to replace immutable metadata', async () => {
      const session = makeSession(auth);
      mocks.assetUploadSession.getByChecksum.mockResolvedValue(session);
      mocks.assetUploadSession.getByOwner.mockResolvedValue(session);
      await expect(sut.create(auth, createDto({ isFavorite: false }))).rejects.toThrow(ConflictException);
      expect(mocks.assetUploadSession.create).not.toHaveBeenCalled();
    });

    it('reserves the full declared size across other pending sessions and current usage', async () => {
      const limitedAuth = AuthFactory.create({ quotaUsageInBytes: 40, quotaSizeInBytes: 100 });
      ({ sut, mocks } = newTestService(AssetUploadSessionService));
      mocks.assetUploadSession.withLock.mockImplementation((_key, callback) => callback(connection));
      mocks.assetUploadSession.getExpired.mockResolvedValue([]);
      mocks.assetUploadSession.getByChecksum.mockResolvedValue(undefined);
      mocks.assetUploadSession.getPendingBytes.mockResolvedValue(56);
      mocks.assetUploadSession.getOwnerQuota.mockResolvedValue({ quotaSizeInBytes: 100, quotaUsageInBytes: 40 });
      await expect(sut.create(limitedAuth, createDto())).rejects.toThrow(BadRequestException);
      expect(mocks.assetUploadSession.create).not.toHaveBeenCalled();
    });

    it('does not expose another owner or shared-link scope', async () => {
      mocks.assetUploadSession.getByOwner.mockResolvedValue(undefined);
      await expect(sut.recover(auth, sessionId)).rejects.toThrow(NotFoundException);
      expect(mocks.assetUploadSession.getByOwner).toHaveBeenCalledWith(sessionId, auth.user.id, null, connection);
    });

    it('rejects expired sessions during recovery', async () => {
      mocks.assetUploadSession.getByOwner.mockResolvedValue(makeSession(auth, { expiresAt: new Date(0) }));
      await expect(sut.recover(auth, sessionId)).rejects.toThrow(NotFoundException);
    });

    it('rejects an unsupported extension before retaining a file', async () => {
      await expect(sut.create(auth, createDto({ filename: 'payload.html' }))).rejects.toThrow(BadRequestException);
      expect(mocks.assetUploadSession.create).not.toHaveBeenCalled();
      expect(mocks.storage.createFile).not.toHaveBeenCalled();
    });
  });

  describe('append', () => {
    it('rejects skipped and future offsets without reading the body', async () => {
      const session = makeSession(auth);
      mocks.assetUploadSession.getByOwner.mockResolvedValue(session);
      await expect(append(session, 3, Buffer.from('d'))).rejects.toThrow(UploadOffsetConflictException);
      expect(mocks.storage.appendStream).not.toHaveBeenCalled();
      expect(mocks.assetUploadSession.withLock).toHaveBeenCalledWith(`session:${sessionId}`, expect.any(Function));
    });

    it('commits a chunk at the exact expected offset', async () => {
      const session = makeSession(auth, { fileSize: 10 });
      arrangeAppend(session);

      await expect(append(session, 2, Buffer.from('cde'))).resolves.toEqual({ offset: 5 });

      expect(mocks.storage.appendStream).toHaveBeenCalledWith(expect.anything(), session.tempPath, 2, 8);
      expect(mocks.assetUploadSession.updateOffset).toHaveBeenCalledWith(
        sessionId,
        2,
        5,
        session.tempPath,
        expect.any(Date),
        false,
        connection,
      );
    });

    it('verifies a complete replay instead of appending duplicate bytes', async () => {
      const session = makeSession(auth);
      mocks.assetUploadSession.getByOwner.mockResolvedValue(session);
      mocks.storage.verifyRange.mockResolvedValue(true);
      await expect(append(session, 0, Buffer.from('ab'))).resolves.toEqual({ offset: 2 });
      expect(mocks.storage.verifyRange).toHaveBeenCalledWith(expect.anything(), session.tempPath, 0, 2, 2);
      expect(mocks.storage.appendStream).not.toHaveBeenCalled();
    });

    it('verifies a matching replay without Content-Length and never appends it', async () => {
      const session = makeSession(auth);
      mocks.assetUploadSession.getByOwner.mockResolvedValue(session);
      mocks.storage.verifyRange.mockResolvedValue(true);
      await expect(
        sut.append(auth, {
          sessionId: session.id,
          offset: '0',
          stream: Readable.from([Buffer.from('ab')]),
        }),
      ).resolves.toEqual({ offset: 2 });
      expect(mocks.storage.verifyRange).toHaveBeenCalledWith(expect.anything(), session.tempPath, 0, undefined, 2);
      expect(mocks.storage.appendStream).not.toHaveBeenCalled();
    });

    it('rejects a replay whose stored bytes differ', async () => {
      const session = makeSession(auth);
      mocks.assetUploadSession.getByOwner.mockResolvedValue(session);
      mocks.storage.verifyRange.mockResolvedValue(false);
      await expect(append(session, 0, Buffer.from('xy'))).rejects.toThrow(UploadOffsetConflictException);
      expect(mocks.storage.appendStream).not.toHaveBeenCalled();
    });

    it('rejects an overlapping partially replayed chunk', async () => {
      const session = makeSession(auth);
      mocks.assetUploadSession.getByOwner.mockResolvedValue(session);
      await expect(append(session, 1, Buffer.from('bcd'))).rejects.toThrow(UploadOffsetConflictException);
      expect(mocks.storage.verifyRange).not.toHaveBeenCalled();
    });

    it('rejects empty and over-limit streams', async () => {
      const session = makeSession(auth, { fileSize: 10 });
      arrangeAppend(session);
      mocks.storage.appendStream
        .mockRejectedValueOnce(new StorageEmptyStreamError())
        .mockRejectedValueOnce(new StorageWriteLimitError());
      await expect(append(session, 2, Buffer.alloc(0))).rejects.toThrow(BadRequestException);
      await expect(append(session, 2, Buffer.from('toolong'))).rejects.toThrow(BadRequestException);
    });

    it('prevents truncation beyond the declared size before writing', async () => {
      const session = makeSession(auth);
      mocks.assetUploadSession.getByOwner.mockResolvedValue(session);
      await expect(append(session, 2, Buffer.from('cdef'))).rejects.toThrow(BadRequestException);
      expect(mocks.storage.appendStream).not.toHaveBeenCalled();
    });

    it('rolls back writes whose actual byte length differs from Content-Length', async () => {
      const session = makeSession(auth, { fileSize: 10 });
      arrangeAppend(session);
      await expect(append(session, 2, Buffer.from('cd'))).rejects.toThrow(BadRequestException);
      expect(mocks.storage.truncate).toHaveBeenCalledWith(session.tempPath, 2);
      expect(mocks.assetUploadSession.updateOffset).not.toHaveBeenCalled();
    });

    it('rolls back an uncommitted disk tail before retrying an append', async () => {
      const session = makeSession(auth, { fileSize: 10 });
      arrangeAppend(session, 4);
      await append(session, 2, Buffer.from('cde'));
      expect(mocks.storage.truncate).toHaveBeenCalledWith(session.tempPath, 2);
      expect(mocks.storage.appendStream).toHaveBeenCalled();
    });

    it('rejects the completed upload when the full-file SHA-1 differs and rolls back the final chunk', async () => {
      const session = makeSession(auth);
      arrangeAppend(session);
      mocks.storage.sha1.mockResolvedValue(Buffer.alloc(20, 1));
      await expect(append(session, 2, Buffer.from('cde'))).rejects.toThrow(BadRequestException);
      expect(mocks.storage.truncate).toHaveBeenCalledWith(session.tempPath, 2);
      expect(mocks.assetUploadSession.updateOffset).not.toHaveBeenCalled();
      expect(mocks.storage.rename).not.toHaveBeenCalled();
    });

    it('finalizes through the existing upload flow with duplicate and Live Photo metadata behavior', async () => {
      const session = makeSession(auth);
      arrangeAppend(session);
      const finalizing = makeSession(auth, {
        offset: 5,
        tempPath: uploadPath(auth.user.id),
        status: AssetUploadSessionDatabaseStatus.Finalizing,
      });
      mocks.assetUploadSession.getByOwner
        .mockResolvedValueOnce(session)
        .mockResolvedValueOnce(session)
        .mockResolvedValue(finalizing);
      mocks.storage.sha1.mockResolvedValue(checksum);
      mocks.assetUploadSession.complete.mockResolvedValue(
        makeSession(auth, {
          offset: 5,
          tempPath: uploadPath(auth.user.id),
          status: AssetUploadSessionDatabaseStatus.Completed,
          assetId,
        }),
      );
      const uploadAsset = vi
        .spyOn(sut, 'uploadAsset')
        .mockResolvedValue({ id: assetId, status: AssetMediaStatus.CREATED });

      await expect(append(session, 2, Buffer.from('cde'))).resolves.toEqual({
        offset: 5,
        asset: { id: assetId, status: AssetMediaStatus.CREATED },
      });

      expect(mocks.storage.rename).toHaveBeenCalledWith(session.tempPath, uploadPath(auth.user.id));
      expect(uploadAsset).toHaveBeenCalledWith(
        auth,
        expect.objectContaining({
          filename: 'photo.jpg',
          isFavorite: true,
          duration: 12,
          visibility: AssetVisibility.Timeline,
          livePhotoVideoId: assetId,
          metadata: [{ key: 'mobileApp', value: { iCloudId: 'photo' } }],
        }),
        expect.objectContaining({
          uuid: sessionId,
          checksum,
          originalPath: uploadPath(auth.user.id),
          originalName: 'photo.jpg',
          size: 5,
        }),
        undefined,
        { deleteFileOnError: false },
      );
      expect(mocks.assetUploadSession.withFinalizationLock).toHaveBeenCalledWith(
        `session:${sessionId}`,
        expect.any(Function),
      );
      expect(mocks.assetUploadSession.complete).toHaveBeenCalledWith(
        sessionId,
        assetId,
        false,
        expect.any(Date),
        connection,
      );
    });

    it('rejects quota overbooking using current usage and every reservation before finalization', async () => {
      const session = makeSession(auth);
      arrangeAppend(session);
      const finalizing = makeSession(auth, {
        offset: 5,
        tempPath: uploadPath(auth.user.id),
        status: AssetUploadSessionDatabaseStatus.Finalizing,
      });
      mocks.assetUploadSession.getByOwner
        .mockResolvedValueOnce(session)
        .mockResolvedValueOnce(session)
        .mockResolvedValue(finalizing);
      mocks.storage.sha1.mockResolvedValue(checksum);
      mocks.assetUploadSession.getOwnerQuota.mockResolvedValue({ quotaSizeInBytes: 100, quotaUsageInBytes: 60 });
      mocks.assetUploadSession.getPendingBytes.mockResolvedValue(50);
      const uploadAsset = vi
        .spyOn(sut, 'uploadAsset')
        .mockResolvedValue({ id: assetId, status: AssetMediaStatus.CREATED });

      await expect(append(session, 2, Buffer.from('cde'))).rejects.toThrow(BadRequestException);

      expect(uploadAsset).not.toHaveBeenCalled();
      expect(mocks.storage.unlink).not.toHaveBeenCalled();
      expect(mocks.assetUploadSession.getPendingBytes).toHaveBeenCalledWith(auth.user.id, connection);
    });

    it('cleans a crash-abandoned finalizing session without retaining it as completed', async () => {
      const session = makeSession(auth, {
        offset: 5,
        tempPath: uploadPath(auth.user.id),
        status: AssetUploadSessionDatabaseStatus.Finalizing,
      });
      mocks.assetUploadSession.getByOwner.mockResolvedValue(session);

      await sut.cancel(auth, sessionId);

      expect(mocks.storage.unlink).toHaveBeenCalledWith(uploadPath(auth.user.id));
      expect(mocks.assetUploadSession.delete).toHaveBeenCalledWith(sessionId, connection);
    });
  });

  describe('cancellation and cleanup', () => {
    it('cancels a partial session and removes only its generated temporary file', async () => {
      const session = makeSession(auth);
      mocks.assetUploadSession.getByOwner.mockResolvedValue(session);
      await sut.cancel(auth, sessionId);
      expect(mocks.storage.unlink).toHaveBeenCalledWith(session.tempPath);
      expect(mocks.assetUploadSession.delete).toHaveBeenCalledWith(sessionId, connection);
    });

    it('cleans the renamed temporary file after a crash before the path update commits', async () => {
      const session = makeSession(auth);
      mocks.assetUploadSession.getByOwner.mockResolvedValue(session);
      mocks.storage.checkFileExists.mockImplementation((path) => Promise.resolve(path === uploadPath(auth.user.id)));
      await sut.cancel(auth, sessionId);
      expect(mocks.storage.unlink).toHaveBeenCalledWith(uploadPath(auth.user.id));
      expect(mocks.storage.unlink).not.toHaveBeenCalledWith(session.tempPath);
      expect(mocks.assetUploadSession.delete).toHaveBeenCalledWith(sessionId, connection);
    });

    it('keeps completed sessions recoverable and never deletes their assets on cancel', async () => {
      const session = makeSession(auth, {
        offset: 5,
        tempPath: uploadPath(auth.user.id),
        status: AssetUploadSessionDatabaseStatus.Completed,
        assetId,
      });
      mocks.assetUploadSession.getByOwner.mockResolvedValue(session);
      await sut.cancel(auth, sessionId);
      expect(mocks.storage.unlink).not.toHaveBeenCalled();
      expect(mocks.assetUploadSession.delete).not.toHaveBeenCalled();
    });

    it('refuses to unlink a session path outside the server-generated paths', async () => {
      mocks.assetUploadSession.getByOwner.mockResolvedValue(makeSession(auth, { tempPath: '/etc/passwd' }));
      await expect(sut.cancel(auth, sessionId)).rejects.toThrow();
      expect(mocks.storage.unlink).not.toHaveBeenCalled();
      expect(mocks.assetUploadSession.delete).not.toHaveBeenCalled();
    });

    it('deletes expired partial files and sessions during nightly cleanup', async () => {
      const session = makeSession(auth, { expiresAt: new Date(0) });
      mocks.assetUploadSession.getExpired.mockResolvedValue([session]);
      mocks.assetUploadSession.getByOwner.mockResolvedValue(session);
      await expect(sut.handleCleanup()).resolves.toBe(JobStatus.Success);
      expect(mocks.storage.unlink).toHaveBeenCalledWith(session.tempPath);
      expect(mocks.assetUploadSession.delete).toHaveBeenCalledWith(sessionId, connection);
    });

    it('removes expired completed recovery state without touching the completed asset', async () => {
      const session = makeSession(auth, {
        expiresAt: new Date(0),
        offset: 5,
        tempPath: uploadPath(auth.user.id),
        status: AssetUploadSessionDatabaseStatus.Completed,
        assetId,
      });
      mocks.assetUploadSession.getExpired.mockResolvedValue([session]);
      mocks.assetUploadSession.getByOwner.mockResolvedValue(session);
      await expect(sut.handleCleanup()).resolves.toBe(JobStatus.Success);
      expect(mocks.storage.unlink).not.toHaveBeenCalled();
      expect(mocks.assetUploadSession.delete).toHaveBeenCalledWith(sessionId, connection);
    });
  });
});
