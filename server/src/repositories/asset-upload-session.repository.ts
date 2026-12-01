import { Injectable } from '@nestjs/common';
import AsyncLock from 'async-lock';
import { sql, type Insertable, type Kysely } from 'kysely';
import { setTimeout } from 'node:timers/promises';
import { InjectKysely } from 'nestjs-kysely';
import { AssetUploadSessionDatabaseStatus } from 'src/enum.js';
import { DB } from 'src/schema/index.js';
import { AssetUploadSessionTable } from 'src/schema/tables/asset-upload-session.table.js';

@Injectable()
export class AssetUploadSessionRepository {
  private readonly finalizationLock = new AsyncLock();

  constructor(@InjectKysely() private db: Kysely<DB>) {}

  async withLock<T>(key: string, callback: (connection: Kysely<DB>) => Promise<T>): Promise<T> {
    const lock = `asset-upload-session:${key}`;
    while (true) {
      const result = await this.db.connection().execute(async (connection) => {
        const { rows } = await sql<{ pg_try_advisory_lock: boolean }>`
          SELECT pg_try_advisory_lock(hashtext(${lock}))
        `.execute(connection);
        if (!rows[0].pg_try_advisory_lock) {
          return { acquired: false as const };
        }
        try {
          return { acquired: true as const, value: await callback(connection) };
        } finally {
          await sql`SELECT pg_advisory_unlock(hashtext(${lock}))`.execute(connection);
        }
      });
      if (result.acquired) {
        return result.value;
      }
      await setTimeout(25);
    }
  }

  withFinalizationLock<T>(key: string, callback: (connection: Kysely<DB>) => Promise<T>): Promise<T> {
    return this.finalizationLock.acquire('upload-session-finalization', () => this.withLock(key, callback));
  }

  getOwnerQuota(ownerId: string, connection: Kysely<DB> = this.db) {
    return connection
      .selectFrom('user')
      .select(['quotaSizeInBytes', 'quotaUsageInBytes'])
      .where('id', '=', ownerId)
      .executeTakeFirst();
  }

  getAssetByChecksum(ownerId: string, checksum: Buffer, connection: Kysely<DB> = this.db) {
    return connection
      .selectFrom('asset')
      .select(['id', 'originalPath'])
      .where('ownerId', '=', ownerId)
      .where('checksum', '=', checksum)
      .where('libraryId', 'is', null)
      .executeTakeFirst();
  }

  getByOwner(id: string, ownerId: string, sharedLinkId: string | null, connection: Kysely<DB> = this.db) {
    return connection
      .selectFrom('asset_upload_session')
      .selectAll()
      .where('id', '=', id)
      .where('ownerId', '=', ownerId)
      .where('sharedLinkId', 'is not distinct from', sharedLinkId)
      .executeTakeFirst();
  }

  getByChecksum(ownerId: string, checksum: Buffer, sharedLinkId: string | null, connection: Kysely<DB> = this.db) {
    return connection
      .selectFrom('asset_upload_session')
      .selectAll()
      .where('ownerId', '=', ownerId)
      .where('checksum', '=', checksum)
      .where('sharedLinkId', 'is not distinct from', sharedLinkId)
      .orderBy(sql`CASE WHEN "status" = 'active' THEN 0 ELSE 1 END`)
      .orderBy('updatedAt', 'desc')
      .executeTakeFirst();
  }

  getExpired(before: Date, ownerId?: string) {
    return this.db
      .selectFrom('asset_upload_session')
      .selectAll()
      .where('expiresAt', '<=', before)
      .$if(!!ownerId, (query) => query.where('ownerId', '=', ownerId!))
      .orderBy('createdAt')
      .execute();
  }

  async getPendingBytes(ownerId: string, connection: Kysely<DB> = this.db): Promise<number> {
    const result = await connection
      .selectFrom('asset_upload_session')
      .select((expression) =>
        expression.fn.coalesce(expression.fn.sum<number>('fileSize'), expression.lit(0)).as('total'),
      )
      .where('ownerId', '=', ownerId)
      .where('status', 'in', [
        sql.lit(AssetUploadSessionDatabaseStatus.Active),
        sql.lit(AssetUploadSessionDatabaseStatus.Finalizing),
      ])
      .where((expression) =>
        expression.or([
          expression('status', '=', sql.lit(AssetUploadSessionDatabaseStatus.Active)),
          expression.and([
            expression('status', '=', sql.lit(AssetUploadSessionDatabaseStatus.Finalizing)),
            expression.not(
              expression.exists(
                expression
                  .selectFrom('asset')
                  .select('id')
                  .whereRef('asset.ownerId', '=', 'asset_upload_session.ownerId')
                  .whereRef('asset.checksum', '=', 'asset_upload_session.checksum')
                  .where('asset.libraryId', 'is', null),
              ),
            ),
          ]),
        ]),
      )
      .executeTakeFirstOrThrow();
    return Number(result.total);
  }

  create(dto: Insertable<AssetUploadSessionTable>, connection: Kysely<DB> = this.db) {
    return connection.insertInto('asset_upload_session').values(dto).returningAll().executeTakeFirstOrThrow();
  }

  updateOffset(
    id: string,
    previousOffset: number,
    offset: number,
    tempPath: string,
    expiresAt: Date,
    finalizing: boolean,
    connection: Kysely<DB>,
  ) {
    return connection
      .updateTable('asset_upload_session')
      .set({
        offset,
        tempPath,
        expiresAt,
        status: finalizing ? AssetUploadSessionDatabaseStatus.Finalizing : AssetUploadSessionDatabaseStatus.Active,
      })
      .where('id', '=', id)
      .where('status', '=', sql.lit(AssetUploadSessionDatabaseStatus.Active))
      .where('offset', '=', previousOffset)
      .returningAll()
      .executeTakeFirst();
  }

  claimFinalization(id: string, expiresAt: Date, connection: Kysely<DB>) {
    return connection
      .updateTable('asset_upload_session')
      .set({ status: AssetUploadSessionDatabaseStatus.Finalizing, expiresAt })
      .where('id', '=', id)
      .where('status', '=', sql.lit(AssetUploadSessionDatabaseStatus.Active))
      .whereRef('offset', '=', 'fileSize')
      .returningAll()
      .executeTakeFirst();
  }
  updatePath(id: string, tempPath: string, connection: Kysely<DB> = this.db) {
    return connection
      .updateTable('asset_upload_session')
      .set({ tempPath })
      .where('id', '=', id)
      .returningAll()
      .executeTakeFirstOrThrow();
  }

  complete(id: string, assetId: string, duplicate: boolean, expiresAt: Date, connection: Kysely<DB> = this.db) {
    return connection
      .updateTable('asset_upload_session')
      .set((expression) => ({
        offset: expression.ref('fileSize'),
        status: duplicate ? AssetUploadSessionDatabaseStatus.Duplicate : AssetUploadSessionDatabaseStatus.Completed,
        assetId,
        expiresAt,
      }))
      .where('id', '=', id)
      .where('status', 'in', [
        sql.lit(AssetUploadSessionDatabaseStatus.Active),
        sql.lit(AssetUploadSessionDatabaseStatus.Finalizing),
      ])
      .returningAll()
      .executeTakeFirst();
  }

  delete(id: string, connection: Kysely<DB> = this.db) {
    return connection.deleteFrom('asset_upload_session').where('id', '=', id).returningAll().executeTakeFirst();
  }
}
