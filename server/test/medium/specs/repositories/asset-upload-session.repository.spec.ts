import { Kysely, type Insertable } from 'kysely';
import { AssetUploadSessionStatus } from 'src/enum.js';
import { AssetUploadSessionRepository } from 'src/repositories/asset-upload-session.repository.js';
import { LoggingRepository } from 'src/repositories/logging.repository.js';
import { DB } from 'src/schema/index.js';
import { AssetUploadSessionTable } from 'src/schema/tables/asset-upload-session.table.js';
import { BaseService } from 'src/services/base.service.js';
import { newMediumService } from 'test/medium.factory.js';
import { newUuid } from 'test/small.factory.js';
import { getKyselyDB } from 'test/utils.js';

let database: Kysely<DB>;

const setup = () => {
  const { ctx } = newMediumService(BaseService, {
    database,
    real: [],
    mock: [LoggingRepository],
  });
  return { ctx, sut: ctx.get(AssetUploadSessionRepository) };
};

const makeInsert = (ownerId: string, overrides: Partial<Insertable<AssetUploadSessionTable>> = {}) =>
  ({
    id: newUuid(),
    ownerId,
    sharedLinkId: null,
    filename: 'photo.jpg',
    fileSize: 100,
    checksum: Buffer.alloc(20, 1),
    tempPath: `/data/upload/${newUuid()}.jpg.part`,
    fileCreatedAt: new Date('2026-01-01T00:00:00Z'),
    fileModifiedAt: new Date('2026-01-02T00:00:00Z'),
    isFavorite: false,
    duration: null,
    visibility: null,
    livePhotoVideoId: null,
    metadata: null,
    expiresAt: new Date(Date.now() + 60_000),
    ...overrides,
  }) as Insertable<AssetUploadSessionTable>;

beforeAll(async () => {
  database = await getKyselyDB();
});

describe(AssetUploadSessionRepository.name, () => {
  it('enforces one active session per owner, checksum and scope', async () => {
    const { ctx, sut } = setup();
    const { user } = await ctx.newUser();
    const checksum = Buffer.alloc(20, 3);
    await sut.create(makeInsert(user.id, { checksum }));

    await expect(sut.create(makeInsert(user.id, { checksum }))).rejects.toThrow();
    await expect(sut.create(makeInsert(user.id, { checksum, sharedLinkId: newUuid() }))).resolves.toEqual(
      expect.objectContaining({ status: AssetUploadSessionStatus.Active }),
    );
  });

  it('allows a new active session after the previous one completes without counting completed quota', async () => {
    const { ctx, sut } = setup();
    const { user } = await ctx.newUser();
    const checksum = Buffer.alloc(20, 4);
    const first = await sut.create(makeInsert(user.id, { checksum, fileSize: 80 }));
    await sut.complete(first.id, newUuid(), false, new Date(Date.now() + 60_000));

    await expect(sut.create(makeInsert(user.id, { checksum }))).resolves.toEqual(
      expect.objectContaining({ status: AssetUploadSessionStatus.Active }),
    );
    await expect(sut.getPendingBytes(user.id)).resolves.toBe(100);
  });

  it('marks a partial session duplicate at the full declared offset', async () => {
    const { ctx, sut } = setup();
    const { user } = await ctx.newUser();
    const session = await sut.create(makeInsert(user.id));
    const assetId = newUuid();

    await expect(sut.complete(session.id, assetId, true, new Date(Date.now() + 60_000))).resolves.toEqual(
      expect.objectContaining({
        offset: 100,
        assetId,
        status: AssetUploadSessionStatus.Duplicate,
      }),
    );
  });

  it('serializes the same session lock across independent repository workers', async () => {
    const worker1 = new AssetUploadSessionRepository(database);
    const worker2 = new AssetUploadSessionRepository(database);
    const events: string[] = [];
    const { promise: gate, resolve: releaseFirst } = Promise.withResolvers<void>();
    const first = worker1.withLock('session:test', async (connection) => {
      events.push('first:start');
      await connection.selectFrom('user').select('id').limit(1).execute();
      await gate;
      events.push('first:end');
    });
    await vi.waitFor(() => expect(events).toEqual(['first:start']));
    const second = worker2.withLock('session:test', () => {
      events.push('second');
      return Promise.resolve();
    });
    await Promise.resolve();
    expect(events).toEqual(['first:start']);
    releaseFirst();
    await Promise.all([first, second]);
    expect(events).toEqual(['first:start', 'first:end', 'second']);
  });

  it('updates only the expected committed offset', async () => {
    const { ctx, sut } = setup();
    const { user } = await ctx.newUser();
    const session = await sut.create(makeInsert(user.id));

    await expect(
      sut.updateOffset(session.id, 1, 2, session.tempPath, session.expiresAt, false, database),
    ).resolves.toBeUndefined();
    const updated = await sut.updateOffset(session.id, 0, 40, session.tempPath, session.expiresAt, false, database);
    expect(updated?.offset).toBe(40);
    await expect(
      sut.updateOffset(session.id, 0, 60, session.tempPath, session.expiresAt, false, database),
    ).resolves.toBeUndefined();
  });

  it('scopes owner, checksum, shared link and expiry queries', async () => {
    const { ctx, sut } = setup();
    const { user: owner } = await ctx.newUser();
    const { user: other } = await ctx.newUser();
    const checksum = Buffer.alloc(20, 5);
    const sharedLinkId = newUuid();
    const active = await sut.create(makeInsert(owner.id, { checksum, sharedLinkId }));
    const expired = await sut.create(makeInsert(owner.id, { checksum, expiresAt: new Date(0) }));

    await expect(sut.getByOwner(active.id, other.id, sharedLinkId)).resolves.toBeUndefined();
    await expect(sut.getByOwner(active.id, owner.id, null)).resolves.toBeUndefined();
    await expect(sut.getByOwner(active.id, owner.id, sharedLinkId)).resolves.toEqual(active);
    await expect(sut.getByChecksum(owner.id, checksum, null)).resolves.toEqual(expired);
    await expect(sut.getExpired(new Date(), owner.id)).resolves.toEqual([expired]);
  });
});
