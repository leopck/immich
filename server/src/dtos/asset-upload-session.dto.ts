import { createZodDto } from '@immich/nestjs-standard-schema/zod';
import z from 'zod';
import { AssetMetadataUpsertItemSchema } from 'src/dtos/asset.dto.js';
import {
  AssetUploadSessionDatabaseStatus,
  AssetUploadSessionStatusSchema,
  AssetVisibilitySchema,
} from 'src/enum.js';
import { isoDatetimeToDate } from 'src/validation.js';

const checksum = z
  .string()
  .length(40)
  .regex(/^[0-9a-f]{40}$/, 'Must be a full-file SHA-1 as 40 lowercase hexadecimal characters');

export class AssetUploadSessionCreateDto extends createZodDto(
  z
    .object({
      filename: z.string().min(1).describe('Original asset filename'),
      fileSize: z.int().positive().max(Number.MAX_SAFE_INTEGER).describe('Complete file size in bytes'),
      checksum: checksum.describe('Full-file SHA-1 checksum'),
      fileCreatedAt: isoDatetimeToDate.describe('File creation date'),
      fileModifiedAt: isoDatetimeToDate.describe('File modification date'),
      isFavorite: z.boolean().optional().describe('Mark as favorite'),
      duration: z.int().min(0).max(Number.MAX_SAFE_INTEGER).optional().describe('Duration in milliseconds'),
      visibility: AssetVisibilitySchema.optional(),
      livePhotoVideoId: z.uuidv4().optional().describe('Existing live photo video asset ID'),
      metadata: z.array(AssetMetadataUpsertItemSchema).optional().describe('Asset metadata items'),
    })
    .meta({ id: 'AssetUploadSessionCreateDto' }),
) {}

export class AssetUploadSessionRecoveryDto extends createZodDto({ checksum }) {}

export class AssetUploadSessionRouteDto extends createZodDto({ sessionId: z.uuidv4() }) {}

export class AssetUploadSessionResponseDto extends createZodDto(
  z.object({
    sessionId: z.uuidv4().optional().describe('Upload session ID'),
    chunkSize: z.int().positive().describe('Maximum chunk size in bytes'),
    offset: z.int().min(0).describe('Committed upload offset'),
    status: AssetUploadSessionStatusSchema.describe('Upload session status'),
    assetId: z.uuidv4().optional().describe('Completed asset ID'),
  }),
) {}

export interface AssetUploadSessionCreateResult {
  response: AssetUploadSessionResponseDto;
  created: boolean;
}


export type AssetUploadSessionEntity = {
  id: string;
  ownerId: string;
  sharedLinkId: string | null;
  filename: string;
  fileSize: number;
  checksum: Buffer;
  offset: number;
  tempPath: string;
  status: AssetUploadSessionDatabaseStatus;
  assetId: string | null;
  fileCreatedAt: Date;
  fileModifiedAt: Date;
  isFavorite: boolean | null;
  duration: number | null;
  visibility: AssetUploadSessionCreateDto['visibility'] | null;
  livePhotoVideoId: string | null;
  metadata: Array<{ key: string; value: Record<string, unknown> }> | null;
  expiresAt: Date;
  createdAt: Date;
  updatedAt: Date;
};
