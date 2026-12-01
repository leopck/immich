import { createHash } from 'node:crypto';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Readable } from 'node:stream';
import { LoggingRepository } from 'src/repositories/logging.repository.js';
import {
  StorageEmptyStreamError,
  StorageRepository,
  StorageWriteLimitError,
} from 'src/repositories/storage.repository.js';
import { automock } from 'test/utils.js';

describe('resumable upload file streaming', () => {
  let directory: string;
  let path: string;
  let sut: StorageRepository;

  beforeEach(async () => {
    directory = await mkdtemp(join(tmpdir(), 'immich-upload-session-'));
    path = join(directory, 'upload.bin');
    sut = new StorageRepository(
      automock(LoggingRepository, { args: [undefined, { getEnv: () => ({}) }], strict: false }),
    );
  });

  afterEach(async () => {
    await rm(directory, { recursive: true, force: true });
  });

  it('appends at the requested position without truncating preceding bytes', async () => {
    await writeFile(path, Buffer.from('abc'));
    const body = Readable.from([Buffer.from('de'), Buffer.from('f')]);

    await expect(sut.appendStream(body, path, 3, 3)).resolves.toBe(3);

    await expect(readFile(path)).resolves.toEqual(Buffer.from('abcdef'));
    await expect(sut.sha1(path)).resolves.toEqual(createHash('sha1').update('abcdef').digest());
  });

  it('rolls back bytes written before exceeding the configured maximum', async () => {
    await writeFile(path, Buffer.from('abc'));
    const body = Readable.from([Buffer.from('de'), Buffer.from('f')]);

    await expect(sut.appendStream(body, path, 3, 2)).rejects.toThrow(StorageWriteLimitError);

    await expect(readFile(path)).resolves.toEqual(Buffer.from('abc'));
  });

  it('rejects an empty final stream and restores the old offset', async () => {
    await writeFile(path, Buffer.from('abc'));
    await expect(sut.appendStream(Readable.from([]), path, 3, 2)).rejects.toThrow(StorageEmptyStreamError);
    await expect(readFile(path)).resolves.toEqual(Buffer.from('abc'));
  });

  it('proves matching replay bytes using only the requested file range', async () => {
    await writeFile(path, Buffer.from('abcdefgh'));
    await expect(sut.verifyRange(Readable.from([Buffer.from('cde')]), path, 2, 3)).resolves.toBe(true);
    await expect(sut.verifyRange(Readable.from([Buffer.from('cde')]), path, 2, undefined, 3)).resolves.toBe(true);
    await expect(sut.verifyRange(Readable.from([Buffer.from('cdef')]), path, 2, undefined, 3)).resolves.toBe(false);
    await expect(sut.verifyRange(Readable.from([Buffer.from('cXe')]), path, 2, 3)).resolves.toBe(false);
    await expect(sut.verifyRange(Readable.from([Buffer.from('cdef')]), path, 2, 3)).resolves.toBe(false);
    await expect(sut.verifyRange(Readable.from([Buffer.from('cd')]), path, 2, 3)).resolves.toBe(false);
    await expect(sut.verifyRange(Readable.from([Buffer.from('cde')]), join(directory, 'deleted'), 2, 3)).resolves.toBe(
      false,
    );
  });
});
