import { Kysely, sql } from 'kysely';

export async function up(db: Kysely<any>): Promise<void> {
  await sql`CREATE TABLE "asset_upload_session" (
  "id" uuid NOT NULL DEFAULT uuid_generate_v4(),
  "ownerId" uuid NOT NULL,
  "sharedLinkId" uuid,
  "filename" character varying NOT NULL,
  "fileSize" bigint NOT NULL,
  "checksum" bytea NOT NULL,
  "offset" bigint NOT NULL DEFAULT 0,
  "tempPath" character varying NOT NULL,
  "status" character varying NOT NULL DEFAULT 'active',
  "assetId" uuid,
  "fileCreatedAt" timestamp with time zone NOT NULL,
  "fileModifiedAt" timestamp with time zone NOT NULL,
  "isFavorite" boolean,
  "duration" bigint,
  "visibility" character varying,
  "livePhotoVideoId" uuid,
  "metadata" jsonb,
  "expiresAt" timestamp with time zone NOT NULL,
  "createdAt" timestamp with time zone NOT NULL DEFAULT now(),
  "updatedAt" timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT "asset_upload_session_ownerId_fkey" FOREIGN KEY ("ownerId") REFERENCES "user" ("id") ON UPDATE CASCADE ON DELETE CASCADE,
  CONSTRAINT "asset_upload_session_offset_check" CHECK ("offset" >= 0 AND "offset" <= "fileSize"),
  CONSTRAINT "asset_upload_session_fileSize_check" CHECK ("fileSize" > 0),
  CONSTRAINT "asset_upload_session_checksum_check" CHECK (octet_length("checksum") = 20),
  CONSTRAINT "asset_upload_session_pkey" PRIMARY KEY ("id"),
  CONSTRAINT "asset_upload_session_status_check" CHECK ("status" IN ('active', 'finalizing', 'completed', 'duplicate'))
);`.execute(db);
  await sql`CREATE UNIQUE INDEX "asset_upload_session_owner_checksum_idx" ON "asset_upload_session" ("ownerId", "checksum") WHERE "status" IN ('active', 'finalizing') AND "sharedLinkId" IS NULL;`.execute(db);
  await sql`CREATE UNIQUE INDEX "asset_upload_session_owner_checksum_shared_link_idx" ON "asset_upload_session" ("ownerId", "checksum", "sharedLinkId") WHERE "status" IN ('active', 'finalizing') AND "sharedLinkId" IS NOT NULL;`.execute(db);
  await sql`CREATE INDEX "asset_upload_session_expiresAt_idx" ON "asset_upload_session" ("expiresAt");`.execute(db);
  await sql`CREATE OR REPLACE TRIGGER "asset_upload_session_updatedAt"
  BEFORE UPDATE ON "asset_upload_session"
  FOR EACH ROW
  EXECUTE FUNCTION updated_at();`.execute(db);
  await sql`INSERT INTO "migration_overrides" ("name", "value") VALUES ('trigger_asset_upload_session_updatedAt', '{"type":"trigger","name":"asset_upload_session_updatedAt","sql":"CREATE OR REPLACE TRIGGER \\"asset_upload_session_updatedAt\\"\\n  BEFORE UPDATE ON \\"asset_upload_session\\"\\n  FOR EACH ROW\\n  EXECUTE FUNCTION updated_at();"}'::jsonb);`.execute(db);
}

export async function down(db: Kysely<any>): Promise<void> {
  await sql`DROP TRIGGER "asset_upload_session_updatedAt" ON "asset_upload_session";`.execute(db);
  await sql`DELETE FROM "migration_overrides" WHERE "name" = 'trigger_asset_upload_session_updatedAt';`.execute(db);
  await sql`DROP TABLE "asset_upload_session";`.execute(db);
}
