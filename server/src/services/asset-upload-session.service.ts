import {
  BadRequestException,
  ConflictException,
  Injectable,
  InternalServerErrorException,
  NotFoundException,
} from '@nestjs/common';
import { Kysely } from 'kysely';
import { isEqual } from 'lodash-es';
import { Readable } from 'node:stream';
import sanitize from 'sanitize-filename';
import { StorageCore } from 'src/cores/storage.core.js';
import { OnJob } from 'src/decorators.js';
import { AssetMediaResponseDto, AssetMediaStatus } from 'src/dtos/asset-media-response.dto.js';
import {
  AssetUploadSessionCreateDto,
  AssetUploadSessionCreateResult,
  AssetUploadSessionEntity,
  AssetUploadSessionRecoveryDto,
  AssetUploadSessionResponseDto,
} from 'src/dtos/asset-upload-session.dto.js';
import { AuthDto } from 'src/dtos/auth.dto.js';
import {
  AssetUploadSessionDatabaseStatus,
  AssetUploadSessionStatus,
  JobName,
  JobStatus,
  Permission,
  QueueName,
  StorageFolder,
} from 'src/enum.js';
import { StorageEmptyStreamError, StorageWriteLimitError } from 'src/repositories/storage.repository.js';
import { DB } from 'src/schema/index.js';
import { AssetMediaService } from 'src/services/asset-media.service.js';
import { getFilenameExtension } from 'src/utils/file.js';
import { mimeTypes } from 'src/utils/mime-types.js';

export class UploadOffsetConflictException extends ConflictException {
  constructor(readonly uploadOffset: number) {
    super('Upload offset does not match the committed offset');
  }
}

type AppendRequest = {
  sessionId: string;
  offset: string;
  contentLength?: string;
  stream: Readable;
};

type AppendResult = {
  offset: number;
  asset?: AssetMediaResponseDto;
};

@Injectable()
export class AssetUploadSessionService extends AssetMediaService {
  async create(auth: AuthDto, dto: AssetUploadSessionCreateDto): Promise<AssetUploadSessionCreateResult> {
    await this.requireUpload(auth);
    if (!mimeTypes.isAsset(dto.filename)) {
      throw new BadRequestException(`Unsupported file type ${dto.filename}`);
    }

    const checksum = Buffer.from(dto.checksum, 'hex');
    const sharedLinkId = auth.sharedLink?.id ?? null;
    await this.cleanupExpired(auth.user.id);
    const duplicate = await this.assetRepository.getByChecksum({
      ownerId: auth.user.id,
      libraryId: undefined,
      checksum,
    });
    if (duplicate) {
      const session = await this.assetUploadSessionRepository.getByChecksum(auth.user.id, checksum, sharedLinkId);
      if (session) {
        await this.assetUploadSessionRepository.withLock(`session:${session.id}`, async (connection) => {
          const current = await this.getOwned(session.id, auth, connection);
          if (
            current &&
            (current.status === AssetUploadSessionDatabaseStatus.Active ||
              current.status === AssetUploadSessionDatabaseStatus.Finalizing)
          ) {
            await this.completeFromAsset(current, duplicate.originalPath, duplicate.id, connection);
          }
        });
      }
      if (auth.sharedLink) {
        await this.addToSharedLink(auth.sharedLink, duplicate.id);
      }
      return {
        created: false,
        response: {
          chunkSize: this.chunkSize,
          offset: dto.fileSize,
          status: AssetUploadSessionStatus.Duplicate,
          assetId: duplicate.id,
        },
      };
    }

    const result = await this.assetUploadSessionRepository.withLock(`owner:${auth.user.id}`, async (connection) => {
      const existing = await this.assetUploadSessionRepository.getByChecksum(
        auth.user.id,
        checksum,
        sharedLinkId,
        connection,
      );
      if (existing) {
        return { existing };
      }

      await this.requireAvailableQuota(auth, dto.fileSize, connection);
      const id = this.cryptoRepository.randomUUID();
      const paths = this.getPaths(auth.user.id, id, dto.filename);
      this.storageRepository.mkdirSync(paths.folder);
      try {
        await this.storageRepository.createFile(paths.partial, Buffer.alloc(0));
        const session = await this.assetUploadSessionRepository.create(
          {
            id,
            ownerId: auth.user.id,
            sharedLinkId,
            filename: dto.filename,
            fileSize: dto.fileSize,
            checksum,
            tempPath: paths.partial,
            fileCreatedAt: dto.fileCreatedAt,
            fileModifiedAt: dto.fileModifiedAt,
            isFavorite: dto.isFavorite ?? null,
            duration: dto.duration ?? null,
            visibility: dto.visibility ?? null,
            livePhotoVideoId: dto.livePhotoVideoId ?? null,
            metadata: dto.metadata ?? null,
            expiresAt: this.expiresAt(),
          },
          connection,
        );
        return { created: { created: true, response: this.mapSession(session) } };
      } catch (error) {
        await this.storageRepository.unlink(paths.partial);
        throw error;
      }
    });
    if (result.created) {
      return result.created;
    }

    const recovery = await this.assetUploadSessionRepository.withLock(
      `session:${result.existing.id}`,
      async (connection) => {
        const current = await this.requireOwned(result.existing.id, auth, connection);
        this.requireNotExpired(current);
        this.requireMatchingMetadata(current, dto);
        if (current.status === AssetUploadSessionDatabaseStatus.Active && current.offset === current.fileSize) {
          return { finalization: current };
        }
        if (current.status === AssetUploadSessionDatabaseStatus.Finalizing && current.offset === current.fileSize) {
          return { finalization: current };
        }
        return { session: current };
      },
    );
    if (recovery.finalization) {
      await this.finalize(auth, recovery.finalization);
      const completed = await this.requireOwned(result.existing.id, auth);
      return { created: false, response: this.mapSession(completed) };
    }
    return { created: false, response: this.mapSession(recovery.session!) };
  }

  async recover(auth: AuthDto, sessionId: string): Promise<AssetUploadSessionResponseDto> {
    await this.requireUpload(auth);
    return this.assetUploadSessionRepository.withLock(`session:${sessionId}`, async (connection) => {
      const session = await this.requireOwned(sessionId, auth, connection);
      this.requireNotExpired(session);
      return this.mapSession(session);
    });
  }
  async inspect(auth: AuthDto, sessionId: string) {
    await this.requireUpload(auth);
    return this.assetUploadSessionRepository.withLock(`session:${sessionId}`, async (connection) => {
      const session = await this.requireOwned(sessionId, auth, connection);
      this.requireNotExpired(session);
      return { session: this.mapSession(session), fileSize: session.fileSize };
    });
  }
  async recoverByChecksum(auth: AuthDto, dto: AssetUploadSessionRecoveryDto) {
    await this.requireUpload(auth);
    const session = await this.assetUploadSessionRepository.getByChecksum(
      auth.user.id,
      Buffer.from(dto.checksum, 'hex'),
      auth.sharedLink?.id ?? null,
    );
    if (!session) {
      throw new NotFoundException('Upload session not found');
    }
    return this.recover(auth, session.id);
  }

  async append(auth: AuthDto, request: AppendRequest): Promise<AppendResult> {
    await this.requireUpload(auth);
    const offset = this.parseByteCount(request.offset, 'Upload-Offset');
    const contentLength =
      request.contentLength === undefined ? undefined : this.parseByteCount(request.contentLength, 'Content-Length');
    if (contentLength === 0) {
      throw new BadRequestException('Upload chunk must not be empty');
    }
    if (contentLength !== undefined && contentLength > this.chunkSize) {
      throw new BadRequestException(`Upload chunk exceeds ${this.chunkSize} bytes`);
    }

    let session = await this.requireOwned(request.sessionId, auth);
    this.requireNotExpired(session);
    if (
      session.status === AssetUploadSessionDatabaseStatus.Active ||
      session.status === AssetUploadSessionDatabaseStatus.Finalizing
    ) {
      const duplicate = await this.assetRepository.getByChecksum({
        ownerId: session.ownerId,
        libraryId: undefined,
        checksum: session.checksum,
      });
      if (duplicate) {
        session = await this.assetUploadSessionRepository.withLock(`session:${session.id}`, async (connection) => {
          const current = await this.requireOwned(session.id, auth, connection);
          await this.completeFromAsset(current, duplicate.originalPath, duplicate.id, connection);
          return current;
        });
        if (auth.sharedLink) {
          await this.addToSharedLink(auth.sharedLink, duplicate.id);
        }
      }
    }

    const outcome = await this.assetUploadSessionRepository.withLock(`session:${session.id}`, async (connection) => {
      session = await this.requireOwned(session.id, auth, connection);
      this.requireNotExpired(session);
      if (offset > session.offset) {
        throw new UploadOffsetConflictException(session.offset);
      }

      if (offset < session.offset) {
        if (contentLength !== undefined && (contentLength < 1 || offset + contentLength > session.offset)) {
          throw new UploadOffsetConflictException(session.offset);
        }
        const maximumBytes = Math.min(this.chunkSize, session.offset - offset);
        const verified = await this.storageRepository.verifyRange(
          request.stream,
          session.tempPath,
          offset,
          contentLength,
          maximumBytes,
        );
        if (!verified) {
          throw new UploadOffsetConflictException(session.offset);
        }
        if (session.status === AssetUploadSessionDatabaseStatus.Active && session.offset === session.fileSize) {
          return { finalization: session, validated: false };
        }
        if (
          session.status === AssetUploadSessionDatabaseStatus.Completed ||
          session.status === AssetUploadSessionDatabaseStatus.Duplicate
        ) {
          return { result: { offset: session.offset, asset: this.getCompletedAsset(session) } };
        }
        return { result: { offset: session.offset } };
      }

      if (session.status !== AssetUploadSessionDatabaseStatus.Active || session.offset === session.fileSize) {
        throw new UploadOffsetConflictException(session.offset);
      }
      if (contentLength !== undefined && offset + contentLength > session.fileSize) {
        throw new BadRequestException('Upload chunk exceeds the declared file size');
      }

      const paths = this.assertSafeSessionPath(session);
      const inputPath = await this.reconcileFile(session, paths);
      const maximum = Math.min(this.chunkSize, session.fileSize - session.offset);
      let bytes: number;
      try {
        bytes = await this.storageRepository.appendStream(request.stream, inputPath, session.offset, maximum);
      } catch (error) {
        if (error instanceof StorageWriteLimitError || error instanceof StorageEmptyStreamError) {
          throw new BadRequestException('Upload chunk is empty or exceeds the remaining allowed size');
        }
        throw error;
      }
      if (contentLength !== undefined && bytes !== contentLength) {
        await this.storageRepository.truncate(inputPath, session.offset);
        throw new BadRequestException('Upload chunk size does not match Content-Length');
      }

      const newOffset = session.offset + bytes;
      const finalizing = newOffset === session.fileSize;
      let committedPath = inputPath;
      if (finalizing) {
        const checksum = await this.storageRepository.sha1(inputPath);
        if (!checksum.equals(session.checksum)) {
          await this.storageRepository.truncate(inputPath, session.offset);
          throw new BadRequestException('Full-file SHA-1 checksum does not match');
        }
        if (inputPath !== paths.final) {
          await this.storageRepository.rename(inputPath, paths.final);
          committedPath = paths.final;
        }
      }

      const updated = await this.assetUploadSessionRepository.updateOffset(
        session.id,
        session.offset,
        newOffset,
        committedPath,
        this.expiresAt(),
        finalizing,
        connection,
      );
      if (!updated) {
        if (committedPath !== inputPath) {
          await this.storageRepository.rename(committedPath, inputPath);
        }
        await this.storageRepository.truncate(inputPath, session.offset);
        throw new UploadOffsetConflictException(session.offset);
      }
      if (finalizing) {
        return { finalization: updated, validated: true };
      }
      return { result: { offset: newOffset } };
    });
    if (outcome.result !== undefined) {
      return outcome.result;
    }
    if (outcome.finalization === undefined) {
      throw new InternalServerErrorException('Upload append produced no result');
    }
    const asset = await this.finalize(auth, outcome.finalization, outcome.validated);
    return { offset: outcome.finalization.offset, asset };
  }

  async cancel(auth: AuthDto, sessionId: string): Promise<void> {
    await this.requireUpload(auth);
    await this.assetUploadSessionRepository.withLock(`session:${sessionId}`, async (connection) => {
      const current = await this.requireOwned(sessionId, auth, connection);
      const completed =
        current.status === AssetUploadSessionDatabaseStatus.Completed ||
        current.status === AssetUploadSessionDatabaseStatus.Duplicate;
      if (completed && !this.isExpired(current)) {
        return;
      }
      if (
        current.status === AssetUploadSessionDatabaseStatus.Active ||
        current.status === AssetUploadSessionDatabaseStatus.Finalizing
      ) {
        const duplicate = await this.assetUploadSessionRepository.getAssetByChecksum(
          current.ownerId,
          current.checksum,
          connection,
        );
        if (duplicate) {
          await this.completeFromAsset(current, duplicate.originalPath, duplicate.id, connection);
          return;
        }
        await this.removeSessionFiles(current);
      }
      await this.assetUploadSessionRepository.delete(current.id, connection);
    });
  }

  @OnJob({ name: JobName.UploadSessionCleanup, queue: QueueName.BackgroundTask })
  async handleCleanup(): Promise<JobStatus> {
    await this.cleanupExpired();
    return JobStatus.Success;
  }

  private async finalize(auth: AuthDto, session: AssetUploadSessionEntity, validated = false) {
    return this.assetUploadSessionRepository.withFinalizationLock(`session:${session.id}`, async (connection) => {
      let current = await this.requireOwned(session.id, auth, connection);
      this.requireNotExpired(current);
      if (
        current.status === AssetUploadSessionDatabaseStatus.Completed ||
        current.status === AssetUploadSessionDatabaseStatus.Duplicate
      ) {
        return this.getCompletedAsset(current);
      }
      if (current.offset !== current.fileSize) {
        throw new UploadOffsetConflictException(current.offset);
      }
      if (current.status === AssetUploadSessionDatabaseStatus.Active) {
        const claimed = await this.assetUploadSessionRepository.claimFinalization(
          current.id,
          this.expiresAt(),
          connection,
        );
        if (!claimed) {
          throw new UploadOffsetConflictException(current.offset);
        }
        current = claimed;
      }
      if (current.status !== AssetUploadSessionDatabaseStatus.Finalizing) {
        throw new UploadOffsetConflictException(current.offset);
      }

      const paths = this.assertSafeSessionPath(current);
      if (current.tempPath === paths.partial) {
        const partialExists = await this.storageRepository.checkFileExists(paths.partial);
        const finalExists = await this.storageRepository.checkFileExists(paths.final);
        if (!partialExists && finalExists) {
          current = await this.assetUploadSessionRepository.updatePath(current.id, paths.final, connection);
        } else if (partialExists) {
          await this.storageRepository.rename(paths.partial, paths.final);
          current = await this.assetUploadSessionRepository.updatePath(current.id, paths.final, connection);
        }
      }
      if (!validated) {
        const checksum = await this.storageRepository.sha1(current.tempPath);
        if (!checksum.equals(current.checksum)) {
          throw new BadRequestException('Full-file SHA-1 checksum does not match');
        }
      }
      await this.requireFinalizationQuota(auth, connection);

      const response = await this.uploadAsset(
        auth,
        {
          filename: current.filename,
          fileCreatedAt: current.fileCreatedAt,
          fileModifiedAt: current.fileModifiedAt,
          isFavorite: current.isFavorite ?? undefined,
          duration: current.duration ?? undefined,
          visibility: current.visibility ?? undefined,
          livePhotoVideoId: current.livePhotoVideoId ?? undefined,
          metadata: current.metadata ?? undefined,
        },
        {
          uuid: current.id,
          checksum: current.checksum,
          originalPath: current.tempPath,
          originalName: current.filename,
          size: current.fileSize,
        },
        undefined,
        { deleteFileOnError: false },
      );
      if (response.status === AssetMediaStatus.DUPLICATE) {
        const duplicate = await this.assetUploadSessionRepository.getAssetByChecksum(
          current.ownerId,
          current.checksum,
          connection,
        );
        if (!duplicate) {
          throw new InternalServerErrorException('Unable to locate the completed duplicate asset');
        }
        await this.removeSessionFiles(current, duplicate.originalPath);
      }
      const completed = await this.assetUploadSessionRepository.complete(
        current.id,
        response.id,
        response.status === AssetMediaStatus.DUPLICATE,
        this.expiresAt(),
        connection,
      );
      if (!completed) {
        const latest = await this.requireOwned(current.id, auth, connection);
        if (
          latest.assetId === response.id &&
          (latest.status === AssetUploadSessionDatabaseStatus.Completed ||
            latest.status === AssetUploadSessionDatabaseStatus.Duplicate)
        ) {
          return response;
        }
        throw new NotFoundException('Upload session not found');
      }
      return response;
    });
  }
  private async completeFromAsset(
    session: AssetUploadSessionEntity,
    originalPath: string,
    assetId: string,
    connection?: Kysely<DB>,
  ) {
    await this.removeSessionFiles(session, originalPath);
    await this.assetUploadSessionRepository.complete(session.id, assetId, true, this.expiresAt(), connection);
  }
  private async removeSessionFiles(session: AssetUploadSessionEntity, preservePath?: string) {
    const paths = this.assertSafeSessionPath(session);
    for (const path of [paths.partial, paths.final]) {
      if (path !== preservePath && (await this.storageRepository.checkFileExists(path))) {
        await this.storageRepository.unlink(path);
      }
    }
  }

  private async cleanupExpired(ownerId?: string) {
    const candidates = await this.assetUploadSessionRepository.getExpired(new Date(), ownerId);
    for (const candidate of candidates) {
      const duplicate = await this.assetRepository.getByChecksum({
        ownerId: candidate.ownerId,
        libraryId: undefined,
        checksum: candidate.checksum,
      });
      await this.assetUploadSessionRepository.withLock(`session:${candidate.id}`, async (connection) => {
        const current = await this.assetUploadSessionRepository.getByOwner(
          candidate.id,
          candidate.ownerId,
          candidate.sharedLinkId,
          connection,
        );
        if (!current || !this.isExpired(current)) {
          return;
        }
        if (
          current.status !== AssetUploadSessionDatabaseStatus.Active &&
          current.status !== AssetUploadSessionDatabaseStatus.Finalizing
        ) {
          await this.assetUploadSessionRepository.delete(current.id, connection);
          return;
        }
        if (duplicate) {
          await this.completeFromAsset(current, duplicate.originalPath, duplicate.id, connection);
          return;
        }
        await this.removeSessionFiles(current);
        await this.assetUploadSessionRepository.delete(current.id, connection);
      });
    }
  }

  private async requireAvailableQuota(auth: AuthDto, fileSize: number, connection: Kysely<DB>) {
    const user = await this.assetUploadSessionRepository.getOwnerQuota(auth.user.id, connection);
    const quotaSize = user?.quotaSizeInBytes ?? auth.user.quotaSizeInBytes;
    if (quotaSize === null) {
      return;
    }
    const usage = user?.quotaUsageInBytes ?? auth.user.quotaUsageInBytes;
    const pending = await this.assetUploadSessionRepository.getPendingBytes(auth.user.id, connection);
    if (usage + pending + fileSize > quotaSize) {
      throw new BadRequestException('Quota has been exceeded!');
    }
  }

  private async requireFinalizationQuota(auth: AuthDto, connection: Kysely<DB>) {
    const user = await this.assetUploadSessionRepository.getOwnerQuota(auth.user.id, connection);
    const quotaSize = user?.quotaSizeInBytes ?? auth.user.quotaSizeInBytes;
    if (quotaSize === null) {
      return;
    }
    const usage = user?.quotaUsageInBytes ?? auth.user.quotaUsageInBytes;
    const pending = await this.assetUploadSessionRepository.getPendingBytes(auth.user.id, connection);
    if (usage + pending > quotaSize) {
      throw new BadRequestException('Quota has been exceeded!');
    }
  }
  private requireUpload(auth: AuthDto) {
    return this.requireAccess({ auth, permission: Permission.AssetUpload, ids: [auth.user.id] });
  }

  private getOwned(id: string, auth: AuthDto, connection?: Kysely<DB>) {
    return this.assetUploadSessionRepository.getByOwner(id, auth.user.id, auth.sharedLink?.id ?? null, connection);
  }

  private async requireOwned(id: string, auth: AuthDto, connection?: Kysely<DB>) {
    const session = await this.getOwned(id, auth, connection);
    if (!session) {
      throw new NotFoundException('Upload session not found');
    }
    return session;
  }

  private requireNotExpired(session: AssetUploadSessionEntity) {
    if (this.isExpired(session)) {
      throw new NotFoundException('Upload session not found');
    }
  }

  private requireMatchingMetadata(session: AssetUploadSessionEntity, dto: AssetUploadSessionCreateDto) {
    const matches =
      session.filename === dto.filename &&
      session.fileSize === dto.fileSize &&
      session.fileCreatedAt.getTime() === dto.fileCreatedAt.getTime() &&
      session.fileModifiedAt.getTime() === dto.fileModifiedAt.getTime() &&
      session.isFavorite === (dto.isFavorite ?? null) &&
      session.duration === (dto.duration ?? null) &&
      session.visibility === (dto.visibility ?? null) &&
      session.livePhotoVideoId === (dto.livePhotoVideoId ?? null) &&
      isEqual(session.metadata, dto.metadata ?? null);
    if (!matches) {
      throw new ConflictException('Upload session metadata is immutable');
    }
  }

  private mapSession(session: AssetUploadSessionEntity): AssetUploadSessionResponseDto {
    let status = AssetUploadSessionStatus.Active;
    if (session.status === AssetUploadSessionDatabaseStatus.Completed) {
      status = AssetUploadSessionStatus.Completed;
    } else if (session.status === AssetUploadSessionDatabaseStatus.Duplicate) {
      status = AssetUploadSessionStatus.Duplicate;
    }
    return {
      sessionId: session.id,
      chunkSize: this.chunkSize,
      offset: session.offset,
      status,
      assetId: session.assetId ?? undefined,
    };
  }

  private getCompletedAsset(session: AssetUploadSessionEntity): AssetMediaResponseDto {
    if (!session.assetId) {
      throw new InternalServerErrorException('Completed upload session has no asset');
    }
    return {
      id: session.assetId,
      status:
        session.status === AssetUploadSessionDatabaseStatus.Duplicate
          ? AssetMediaStatus.DUPLICATE
          : AssetMediaStatus.CREATED,
    };
  }

  private getPaths(ownerId: string, sessionId: string, filename: string) {
    const finalName = sanitize(`${sessionId}${getFilenameExtension(filename)}`);
    const final = StorageCore.getNestedPath(StorageFolder.Upload, ownerId, finalName);
    return {
      folder: StorageCore.getNestedFolder(StorageFolder.Upload, ownerId, finalName),
      final,
      partial: `${final}.part`,
    };
  }

  private assertSafeSessionPath(session: AssetUploadSessionEntity) {
    const paths = this.getPaths(session.ownerId, session.id, session.filename);
    if (session.tempPath !== paths.partial && session.tempPath !== paths.final) {
      throw new InternalServerErrorException('Upload session has an invalid temporary path');
    }
    return paths;
  }

  private async reconcileFile(
    session: AssetUploadSessionEntity,
    paths: { final: string; partial: string },
  ): Promise<string> {
    let inputPath = session.tempPath;
    if (!(await this.storageRepository.checkFileExists(inputPath))) {
      const alternate = inputPath === paths.final ? paths.partial : paths.final;
      if (!(await this.storageRepository.checkFileExists(alternate))) {
        throw new UploadOffsetConflictException(session.offset);
      }
      inputPath = alternate;
    }
    const stat = await this.storageRepository.stat(inputPath);
    if (stat.size < session.offset) {
      throw new UploadOffsetConflictException(session.offset);
    }
    if (stat.size > session.offset) {
      if (inputPath === paths.final) {
        await this.storageRepository.rename(paths.final, paths.partial);
        inputPath = paths.partial;
      }
      await this.storageRepository.truncate(inputPath, session.offset);
    }
    return inputPath;
  }

  private parseByteCount(value: string, name: string) {
    if (!/^\d+$/.test(value)) {
      throw new BadRequestException(`${name} must be a non-negative integer`);
    }
    const parsed = Number(value);
    if (!Number.isSafeInteger(parsed)) {
      throw new BadRequestException(`${name} is too large`);
    }
    return parsed;
  }

  private get chunkSize() {
    return this.configRepository.getEnv().upload.chunkSizeBytes;
  }

  private expiresAt() {
    const hours = this.configRepository.getEnv().upload.sessionTtlHours;
    return new Date(Date.now() + hours * 60 * 60 * 1000);
  }

  private isExpired(session: AssetUploadSessionEntity) {
    return session.expiresAt.getTime() <= Date.now();
  }
}
