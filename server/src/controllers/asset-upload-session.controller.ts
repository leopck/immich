import {
  Body,
  Controller,
  Delete,
  Get,
  Head,
  Headers,
  HttpCode,
  HttpStatus,
  Param,
  Patch,
  Post,
  Query,
  Req,
  Res,
  UnsupportedMediaTypeException,
} from '@nestjs/common';
import {
  ApiBody,
  ApiConsumes,
  ApiCreatedResponse,
  ApiHeader,
  ApiNoContentResponse,
  ApiOkResponse,
  ApiTags,
} from '@nestjs/swagger';
import type { Response } from 'express';
import { Endpoint, HistoryBuilder } from 'src/decorators.js';
import { AssetMediaResponseDto } from 'src/dtos/asset-media-response.dto.js';
import {
  AssetUploadSessionCreateDto,
  AssetUploadSessionRecoveryDto,
  AssetUploadSessionResponseDto,
  AssetUploadSessionRouteDto,
} from 'src/dtos/asset-upload-session.dto.js';
import type { AuthDto } from 'src/dtos/auth.dto.js';
import { ApiTag, Permission, RouteKey } from 'src/enum.js';
import { Auth, Authenticated, type AuthenticatedRequest } from 'src/middleware/auth.guard.js';
import { AssetUploadSessionService, UploadOffsetConflictException } from 'src/services/asset-upload-session.service.js';

@ApiTags(ApiTag.Assets)
@Controller(`${RouteKey.Asset}/upload-session`)
export class AssetUploadSessionController {
  constructor(private service: AssetUploadSessionService) {}

  @Post()
  @Authenticated({ permission: Permission.AssetUpload, sharedLink: true })
  @ApiCreatedResponse({ type: AssetUploadSessionResponseDto })
  @ApiOkResponse({ type: AssetUploadSessionResponseDto })
  @Endpoint({
    summary: 'Start or resume a chunked asset upload',
    description: 'Creates or recovers a resumable upload session, or returns an existing duplicate asset.',
    history: new HistoryBuilder().added('v2').beta('v2'),
  })
  async create(
    @Auth() auth: AuthDto,
    @Body() dto: AssetUploadSessionCreateDto,
    @Res({ passthrough: true }) response: Response,
  ): Promise<AssetUploadSessionResponseDto> {
    const result = await this.service.create(auth, dto);
    if (!result.created) {
      response.status(HttpStatus.OK);
    }
    response.setHeader('Cache-Control', 'no-store');
    return result.response;
  }

  @Get()
  @Authenticated({ permission: Permission.AssetUpload, sharedLink: true })
  @ApiOkResponse({ type: AssetUploadSessionResponseDto })
  @Endpoint({
    summary: 'Recover an upload session by checksum',
    description: 'Returns the latest resumable upload session for the authenticated owner and checksum scope.',
    history: new HistoryBuilder().added('v2').beta('v2'),
  })
  async recoverByChecksum(
    @Auth() auth: AuthDto,
    @Query() dto: AssetUploadSessionRecoveryDto,
    @Res({ passthrough: true }) response: Response,
  ) {
    response.setHeader('Cache-Control', 'no-store');
    return this.service.recoverByChecksum(auth, dto);
  }

  @Get(':sessionId')
  @Authenticated({ permission: Permission.AssetUpload, sharedLink: true })
  @ApiOkResponse({ type: AssetUploadSessionResponseDto })
  @Endpoint({
    summary: 'Recover an upload session',
    description: 'Returns the current state of a resumable upload session owned by this authentication scope.',
    history: new HistoryBuilder().added('v2').beta('v2'),
  })
  recover(
    @Auth() auth: AuthDto,
    @Param() { sessionId }: AssetUploadSessionRouteDto,
    @Res({ passthrough: true }) response: Response,
  ) {
    response.setHeader('Cache-Control', 'no-store');
    return this.service.recover(auth, sessionId);
  }

  @Head(':sessionId')
  @Authenticated({ permission: Permission.AssetUpload, sharedLink: true })
  @HttpCode(HttpStatus.NO_CONTENT)
  @ApiNoContentResponse({ description: 'Current committed upload offset' })
  @Endpoint({
    summary: 'Inspect an upload session',
    description: 'Returns the authoritative committed upload offset and complete file size.',
    history: new HistoryBuilder().added('v2').beta('v2'),
  })
  async inspect(@Auth() auth: AuthDto, @Param() { sessionId }: AssetUploadSessionRouteDto, @Res() response: Response) {
    const { session, fileSize } = await this.service.inspect(auth, sessionId);
    response.set({
      'Upload-Offset': session.offset,
      'Upload-Length': fileSize,
      'Upload-Limit': `max-append-size=${session.chunkSize}`,
      'Cache-Control': 'no-store',
    });
    response.status(HttpStatus.NO_CONTENT).send();
  }

  @Patch(':sessionId')
  @Authenticated({ permission: Permission.AssetUpload, sharedLink: true })
  @HttpCode(HttpStatus.NO_CONTENT)
  @ApiConsumes('application/offset+octet-stream')
  @ApiBody({ schema: { type: 'string', format: 'binary' } })
  @ApiNoContentResponse({ description: 'Chunk appended or idempotent replay verified' })
  @ApiHeader({ name: 'Upload-Offset', description: 'Current committed byte offset', required: true })
  @ApiOkResponse({ type: AssetMediaResponseDto, description: 'Upload completed' })
  @Endpoint({
    summary: 'Append an upload chunk',
    description:
      'Streams raw bytes at the committed offset and finalizes an asset after exact size and SHA-1 validation.',
    history: new HistoryBuilder().added('v2').beta('v2'),
  })
  async append(
    @Auth() auth: AuthDto,
    @Param() { sessionId }: AssetUploadSessionRouteDto,
    @Headers('content-type') contentType: string,
    @Headers('upload-offset') offset: string,
    @Headers('content-length') contentLength: string | undefined,
    @Req() request: AuthenticatedRequest,
    @Res({ passthrough: true }) response: Response,
  ): Promise<AssetMediaResponseDto | undefined> {
    if (contentType?.split(';', 1)[0].trim().toLowerCase() !== 'application/offset+octet-stream') {
      throw new UnsupportedMediaTypeException('Content-Type must be application/offset+octet-stream');
    }
    try {
      const result = await this.service.append(auth, {
        sessionId,
        offset,
        contentLength,
        stream: request,
      });
      response.setHeader('Upload-Offset', result.offset);
      response.setHeader('Cache-Control', 'no-store');
      if (result.asset) {
        response.status(HttpStatus.OK);
      }
      return result.asset;
    } catch (error) {
      if (error instanceof UploadOffsetConflictException) {
        response.setHeader('Upload-Offset', error.uploadOffset);
        response.setHeader('Cache-Control', 'no-store');
      }
      throw error;
    }
  }

  @Delete(':sessionId')
  @Authenticated({ permission: Permission.AssetUpload, sharedLink: true })
  @HttpCode(HttpStatus.NO_CONTENT)
  @ApiNoContentResponse({ description: 'Upload session cancelled' })
  @Endpoint({
    summary: 'Cancel an upload session',
    description:
      'Deletes an active upload session and its server-generated partial file without changing completed assets.',
    history: new HistoryBuilder().added('v2').beta('v2'),
  })
  cancel(@Auth() auth: AuthDto, @Param() { sessionId }: AssetUploadSessionRouteDto) {
    return this.service.cancel(auth, sessionId);
  }
}
