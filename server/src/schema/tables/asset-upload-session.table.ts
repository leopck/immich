import {
  Check,
  Column,
  CreateDateColumn,
  ForeignKeyColumn,
  Index,
  PrimaryGeneratedColumn,
  Table,
  UpdateDateColumn,
  type Generated,
  type Timestamp,
} from '@immich/sql-tools';
import { UpdatedAtTrigger } from 'src/decorators.js';
import { AssetUploadSessionDatabaseStatus, AssetVisibility } from 'src/enum.js';
import { UserTable } from 'src/schema/tables/user.table.js';

@Table('asset_upload_session')
@UpdatedAtTrigger('asset_upload_session_updatedAt')
@Index({
  name: 'asset_upload_session_owner_checksum_idx',
  columns: ['ownerId', 'checksum'],
  unique: true,
  where: `"status" IN ('active', 'finalizing') AND "sharedLinkId" IS NULL`,
})
@Index({
  name: 'asset_upload_session_owner_checksum_shared_link_idx',
  columns: ['ownerId', 'checksum', 'sharedLinkId'],
  unique: true,
  where: `"status" IN ('active', 'finalizing') AND "sharedLinkId" IS NOT NULL`,
})
@Index({ columns: ['expiresAt'] })
@Check({ name: 'asset_upload_session_offset_check', expression: '"offset" >= 0 AND "offset" <= "fileSize"' })
@Check({ name: 'asset_upload_session_fileSize_check', expression: '"fileSize" > 0' })
@Check({ name: 'asset_upload_session_checksum_check', expression: 'octet_length("checksum") = 20' })
@Check({
  name: 'asset_upload_session_status_check',
  expression: `"status" IN ('active', 'finalizing', 'completed', 'duplicate')`,
})
export class AssetUploadSessionTable {
  @PrimaryGeneratedColumn()
  id!: Generated<string>;

  @ForeignKeyColumn(() => UserTable, { onUpdate: 'CASCADE', onDelete: 'CASCADE' })
  ownerId!: string;

  @Column({ type: 'uuid', nullable: true })
  sharedLinkId!: string | null;

  @Column()
  filename!: string;

  @Column({ type: 'bigint' })
  fileSize!: number;

  @Column({ type: 'bytea' })
  checksum!: Buffer;

  @Column({ type: 'bigint', default: 0 })
  offset!: Generated<number>;

  @Column()
  tempPath!: string;

  @Column({ type: 'character varying', default: 'active' })
  status!: Generated<AssetUploadSessionDatabaseStatus>;

  @Column({ type: 'uuid', nullable: true })
  assetId!: string | null;

  @Column({ type: 'timestamp with time zone' })
  fileCreatedAt!: Timestamp;

  @Column({ type: 'timestamp with time zone' })
  fileModifiedAt!: Timestamp;

  @Column({ type: 'boolean', nullable: true })
  isFavorite!: boolean | null;

  @Column({ type: 'bigint', nullable: true })
  duration!: number | null;

  @Column({ type: 'character varying', nullable: true })
  visibility!: AssetVisibility | null;

  @Column({ type: 'uuid', nullable: true })
  livePhotoVideoId!: string | null;

  @Column({ type: 'jsonb', nullable: true })
  metadata!: Array<{ key: string; value: Record<string, unknown> }> | null;

  @Column({ type: 'timestamp with time zone' })
  expiresAt!: Timestamp;

  @CreateDateColumn()
  createdAt!: Generated<Timestamp>;

  @UpdateDateColumn()
  updatedAt!: Generated<Timestamp>;
}
