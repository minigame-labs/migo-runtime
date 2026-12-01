/*
 * Images and media (MIGO_HOST_SERVICE_IMAGE) through the system's own pickers and confirmations:
 *
 *   chooseImage, chooseMedia   the gallery picker (PhotoViewPicker), or the camera picker when content allows only the
 *                              camera; each pick copied into the host's staging directory and handed over
 *   chooseMessageFile          the document picker
 *   saveImageToPhotosAlbum     the system's save confirmation (showAssetsCreationDialog: no permission, the player
 *                              decides each time), then the file written into the asset it created
 *   saveFileToDisk             the document picker's save dialog
 *   compressImage              decoded, scaled to the asked size, re-encoded (JPEG, PNG for an image with alpha)
 *   previewImage, previewMedia a full-screen viewer, answered once shown; a tap closes it
 *
 * A picked file is the player's original: it is copied before it is named in a result, and the copy is the host's
 * to hand over (the engine moves it into the session's /tmp). A dismissed picker or dialog is the failure "cancel".
 */

import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { cameraPicker } from '@kit.CameraKit';
import { fileIo, fileUri, picker } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';
import { media } from '@kit.MediaKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { ComponentContent, UIContext } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';

import { MigoHostServiceReply, MigoHostServiceRequest } from './MigoHostServices';
import {
  MIGO_IMAGE_CHOOSE_IMAGE, MIGO_IMAGE_CHOOSE_MEDIA, MIGO_IMAGE_CHOOSE_MESSAGE_FILE, MIGO_IMAGE_COMPRESS_IMAGE,
  MIGO_IMAGE_PREVIEW_IMAGE, MIGO_IMAGE_PREVIEW_MEDIA, MIGO_IMAGE_SAVE_FILE_TO_DISK, MIGO_IMAGE_SAVE_IMAGE_TO_PHOTOS_ALBUM
} from './MigoHostServiceNumbers';

const LOG_DOMAIN: number = 0xF000;
const LOG_TAG: string = 'migo-host';
const CANCEL: string = 'cancel';
const IMAGE_EXTENSIONS: string[] = ['jpg', 'jpeg', 'png', 'gif', 'bmp', 'webp', 'heic', 'heif'];
const VIDEO_EXTENSIONS: string[] = ['mp4', 'mov', 'm4v', '3gp', 'mkv', 'webm', 'avi'];

function reasonOf(e: Object): string {
  const error: BusinessError = e as BusinessError;
  return error.message !== undefined && error.message.length > 0 ? error.message : String(e);
}

function extensionOf(name: string): string {
  const base: string = name.substring(name.lastIndexOf('/') + 1);
  const dot: number = base.lastIndexOf('.');
  return dot < 0 ? '' : base.substring(dot + 1).toLowerCase();
}

function stringsOf(request: MigoHostServiceRequest, key: string): string[] {
  const value: Object | undefined = request[key];
  if (!Array.isArray(value)) {
    return [];
  }
  return (value as Object[]).filter((item: Object) => typeof item === 'string').map((item: Object) => item as string);
}

function countOf(request: MigoHostServiceRequest, fallback: number): number {
  const value: Object | undefined = request['count'];
  if (typeof value !== 'number' || !Number.isFinite(value as number)) {
    return fallback;
  }
  return Math.max(1, Math.min(fallback, Math.floor(value as number)));
}

class StagedFile {
  path: string;
  name: string;

  constructor(path: string, name: string) {
    this.path = path;
    this.name = name;
  }
}

/* A page of the viewer: an image or a video, by URL or path. */
class PreviewPage {
  url: string;
  video: boolean;
  poster: string;

  constructor(url: string, video: boolean, poster: string) {
    this.url = url;
    this.video = video;
    this.poster = poster;
  }
}

class PreviewModel {
  pages: PreviewPage[];
  current: number;
  close: () => void;

  constructor(pages: PreviewPage[], current: number, close: () => void) {
    this.pages = pages;
    this.current = current;
    this.close = close;
  }
}

/* A local path as the Image and Video components load it. */
function sourceOf(url: string): string {
  return url.startsWith('/') ? fileUri.getUriFromPath(url) : url;
}

@Builder
function previewBuilder(model: PreviewModel) {
  Swiper() {
    ForEach(model.pages, (page: PreviewPage) => {
      Stack() {
        if (page.video) {
          Video({ src: sourceOf(page.url), previewUri: page.poster.length > 0 ? sourceOf(page.poster) : undefined })
            .width('100%')
            .height('100%')
            .objectFit(ImageFit.Contain)
        } else {
          Image(sourceOf(page.url))
            .width('100%')
            .height('100%')
            .objectFit(ImageFit.Contain)
        }
      }
      .width('100%')
      .height('100%')
      .onClick(() => {
        model.close();
      })
    }, (page: PreviewPage, index: number) => `${index}:${page.url}`)
  }
  .index(model.current)
  .loop(false)
  .width('100%')
  .height('100%')
  .backgroundColor(Color.Black)
}

export class MigoImages {
  private readonly context: common.UIAbilityContext;
  private readonly ui: UIContext;
  private staged: number = 0;

  constructor(context: common.UIAbilityContext, ui: UIContext) {
    this.context = context;
    this.ui = ui;
  }

  call(method: number, request: MigoHostServiceRequest, reply: MigoHostServiceReply | null): void {
    if (reply === null) {
      return;
    }
    switch (method) {
      case MIGO_IMAGE_CHOOSE_IMAGE:
        this.chooseImage(request, reply);
        return;
      case MIGO_IMAGE_CHOOSE_MEDIA:
        this.chooseMedia(request, reply);
        return;
      case MIGO_IMAGE_CHOOSE_MESSAGE_FILE:
        this.chooseMessageFile(request, reply);
        return;
      case MIGO_IMAGE_SAVE_IMAGE_TO_PHOTOS_ALBUM:
        this.saveToAlbum(request, reply);
        return;
      case MIGO_IMAGE_SAVE_FILE_TO_DISK:
        this.saveToDisk(request, reply);
        return;
      case MIGO_IMAGE_COMPRESS_IMAGE:
        this.compress(request, reply);
        return;
      case MIGO_IMAGE_PREVIEW_IMAGE: {
        const urls: string[] = stringsOf(request, 'urls');
        const current: string = typeof request['current'] === 'string' ? request['current'] as string : '';
        const pages: PreviewPage[] = urls.map((url: string) => new PreviewPage(url, false, ''));
        this.preview(pages, Math.max(0, urls.indexOf(current)), reply);
        return;
      }
      case MIGO_IMAGE_PREVIEW_MEDIA: {
        const sources: Object | undefined = request['sources'];
        const pages: PreviewPage[] = [];
        if (Array.isArray(sources)) {
          for (const item of sources as Object[]) {
            const source: Record<string, Object> = item as Record<string, Object>;
            const url: Object | undefined = source['url'];
            if (typeof url !== 'string') {
              continue;
            }
            const video: boolean = source['type'] === 'video';
            const poster: Object | undefined = source['poster'];
            pages.push(new PreviewPage(url as string, video, video && typeof poster === 'string' ? poster as string : ''));
          }
        }
        const current: Object | undefined = request['current'];
        this.preview(pages, typeof current === 'number' ? Math.max(0, Math.floor(current as number)) : 0, reply);
        return;
      }
      default:
        reply.fail('not supported');
    }
  }

  // ---- staging --------------------------------------------------------------------------------

  /* A new path in the host's staging directory, on the session's volume so the engine can move it. */
  private stagingPath(extension: string): string {
    const directory: string = `${this.context.cacheDir}/migo-host`;
    if (!fileIo.accessSync(directory)) {
      fileIo.mkdirSync(directory, true);
    }
    this.staged++;
    return `${directory}/${Date.now()}-${this.staged}${extension.length > 0 ? '.' + extension : ''}`;
  }

  /* A copy of the picked `uri` in the staging directory. */
  private copyIn(uri: string, extension: string): string {
    return this.copyNamed(uri, extension).path;
  }

  /* A copy of the picked `uri`, and the name the file has where it was picked (a gallery item's display name: its URI
   * does not end in it). */
  private copyNamed(uri: string, extension: string): StagedFile {
    const source: fileIo.File = fileIo.openSync(uri, fileIo.OpenMode.READ_ONLY);
    try {
      const name: string = source.name;
      // The copy keeps the picked file's own extension: what it is, whatever the URI ends in.
      const target: string = this.stagingPath(extensionOf(name) || extension);
      fileIo.copyFileSync(source.fd, target);
      return new StagedFile(target, name);
    } finally {
      fileIo.closeSync(source);
    }
  }

  // ---- choosing -------------------------------------------------------------------------------

  /* Only the camera when content allows only it; the gallery (which offers the camera too) otherwise. */
  private cameraOnly(request: MigoHostServiceRequest): boolean {
    const sources: string[] = stringsOf(request, 'sourceType');
    return sources.length > 0 && !sources.includes('album');
  }

  private chooseImage(request: MigoHostServiceRequest, reply: MigoHostServiceReply): void {
    this.pick(request, photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE, countOf(request, 9), [cameraPicker.PickerMediaType.PHOTO])
      .then((uris: string[]) => {
        const paths: string[] = [];
        const files: Record<string, Object>[] = [];
        for (const uri of uris) {
          const path: string = this.copyIn(uri, extensionOf(uri) || 'jpg');
          paths.push(path);
          files.push({ 'path': path, 'size': fileIo.statSync(path).size });
        }
        reply.succeed({ 'tempFilePaths': paths, 'tempFiles': files });
      }).catch((e: Object) => {
        reply.fail(e instanceof Error && (e as Error).message === CANCEL ? CANCEL : reasonOf(e));
      });
  }

  private chooseMedia(request: MigoHostServiceRequest, reply: MigoHostServiceReply): void {
    const types: string[] = stringsOf(request, 'mediaType');
    const both: boolean = types.length === 0 || types.includes('mix') || (types.includes('image') && types.includes('video'));
    const videosOnly: boolean = !both && types.includes('video');
    const mime: photoAccessHelper.PhotoViewMIMETypes = both ? photoAccessHelper.PhotoViewMIMETypes.IMAGE_VIDEO_TYPE :
      videosOnly ? photoAccessHelper.PhotoViewMIMETypes.VIDEO_TYPE : photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
    const cameraTypes: cameraPicker.PickerMediaType[] = both ?
      [cameraPicker.PickerMediaType.PHOTO, cameraPicker.PickerMediaType.VIDEO] :
      videosOnly ? [cameraPicker.PickerMediaType.VIDEO] : [cameraPicker.PickerMediaType.PHOTO];
    this.pick(request, mime, countOf(request, 9), cameraTypes).then(async (uris: string[]) => {
      const items: Record<string, Object>[] = [];
      let sawImage: boolean = false;
      let sawVideo: boolean = false;
      for (const uri of uris) {
        const extension: string = extensionOf(uri);
        const video: boolean = VIDEO_EXTENSIONS.includes(extension);
        const path: string = this.copyIn(uri, extension || (video ? 'mp4' : 'jpg'));
        if (video) {
          sawVideo = true;
          items.push(await this.describeVideo(path));
        } else {
          sawImage = true;
          const size: image.Size = this.imageSize(path);
          items.push({
            'tempFilePath': path, 'size': fileIo.statSync(path).size, 'width': size.width, 'height': size.height,
            'fileType': 'image'
          });
        }
      }
      reply.succeed({ 'type': sawImage && sawVideo ? 'mix' : sawVideo ? 'video' : 'image', 'tempFiles': items });
    }).catch((e: Object) => {
      reply.fail(e instanceof Error && (e as Error).message === CANCEL ? CANCEL : reasonOf(e));
    });
  }

  /* The picked URIs, or a rejection with "cancel" when the player picked nothing. */
  private async pick(request: MigoHostServiceRequest, mime: photoAccessHelper.PhotoViewMIMETypes, count: number,
    cameraTypes: cameraPicker.PickerMediaType[]): Promise<string[]> {
    if (this.cameraOnly(request)) {
      const result: cameraPicker.PickerResult =
        await cameraPicker.pick(this.context, cameraTypes, new cameraPicker.PickerProfile());
      if (result.resultCode !== 0 || result.resultUri.length === 0) {
        throw new Error(CANCEL);
      }
      return [result.resultUri];
    }
    const options: photoAccessHelper.PhotoSelectOptions = new photoAccessHelper.PhotoSelectOptions();
    options.MIMEType = mime;
    options.maxSelectNumber = count;
    const result: photoAccessHelper.PhotoSelectResult = await new photoAccessHelper.PhotoViewPicker().select(options);
    if (result.photoUris.length === 0) {
      throw new Error(CANCEL);
    }
    return result.photoUris;
  }

  private imageSize(path: string): image.Size {
    const source: image.ImageSource = image.createImageSource(path);
    try {
      return source.getImageInfoSync().size;
    } finally {
      source.release();
    }
  }

  /* A video's item: its length, size and a cover frame (when one can be taken). */
  private async describeVideo(path: string): Promise<Record<string, Object>> {
    const item: Record<string, Object> = {
      'tempFilePath': path, 'size': fileIo.statSync(path).size, 'duration': 0, 'width': 0, 'height': 0,
      'fileType': 'video'
    };
    const file: fileIo.File = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
    try {
      const extractor: media.AVMetadataExtractor = await media.createAVMetadataExtractor();
      extractor.fdSrc = { fd: file.fd };
      const metadata: media.AVMetadata = await extractor.fetchMetadata();
      item['duration'] = Number(metadata.duration ?? '0') / 1000;
      item['width'] = Number(metadata.videoWidth ?? 0);
      item['height'] = Number(metadata.videoHeight ?? 0);
      await extractor.release();
      const generator: media.AVImageGenerator = await media.createAVImageGenerator();
      generator.fdSrc = { fd: file.fd };
      const frame: image.PixelMap = await generator.fetchFrameByTime(0,
        media.AVImageQueryOptions.AV_IMAGE_QUERY_CLOSEST_SYNC, { width: -1, height: -1 });
      const cover: string = this.stagingPath('jpg');
      const bytes: ArrayBuffer = await image.createImagePacker().packToData(frame, { format: 'image/jpeg', quality: 80 });
      this.write(cover, bytes);
      item['thumbTempFilePath'] = cover;
      await generator.release();
    } catch (e) {
      hilog.info(LOG_DOMAIN, LOG_TAG, 'video not described: %{public}s', reasonOf(e));
    } finally {
      fileIo.closeSync(file);
    }
    return item;
  }

  /* Images and videos come from the gallery, as the Android SDK's picker offers them; anything else from the documents
   * picker. */
  private chooseMessageFile(request: MigoHostServiceRequest, reply: MigoHostServiceReply): void {
    const wanted: string = typeof request['type'] === 'string' ? request['type'] as string : 'all';
    const count: number = countOf(request, 100);
    let picking: Promise<string[]>;
    if (wanted === 'image' || wanted === 'video') {
      const options: photoAccessHelper.PhotoSelectOptions = new photoAccessHelper.PhotoSelectOptions();
      options.MIMEType = wanted === 'image' ? photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE :
        photoAccessHelper.PhotoViewMIMETypes.VIDEO_TYPE;
      options.maxSelectNumber = count;
      picking = new photoAccessHelper.PhotoViewPicker().select(options)
        .then((result: photoAccessHelper.PhotoSelectResult) => result.photoUris);
    } else {
      const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
      options.maxSelectNumber = count;
      const extensions: string[] = stringsOf(request, 'extension').map((e: string) => e.replace(/^\./, '').toLowerCase());
      if (wanted === 'file' && extensions.length > 0) {
        options.fileSuffixFilters = [extensions.map((e: string) => '.' + e).join(',')];
      }
      picking = new picker.DocumentViewPicker(this.context).select(options);
    }
    picking.then((uris: string[]) => {
      if (uris.length === 0) {
        reply.fail(CANCEL);
        return;
      }
      const files: Record<string, Object>[] = [];
      for (const uri of uris) {
        const staged: StagedFile = this.copyNamed(uri, extensionOf(uri));
        const extension: string = extensionOf(staged.name);
        const stat: fileIo.Stat = fileIo.statSync(staged.path);
        const type: string = IMAGE_EXTENSIONS.includes(extension) ? 'image' :
          VIDEO_EXTENSIONS.includes(extension) ? 'video' : 'file';
        files.push({
          'path': staged.path, 'size': stat.size, 'name': staged.name, 'type': type,
          'time': Math.floor(Date.now() / 1000)
        });
      }
      reply.succeed({ 'tempFiles': files });
    }).catch((e: BusinessError) => {
      reply.fail(reasonOf(e));
    });
  }

  // ---- saving ---------------------------------------------------------------------------------

  private saveToAlbum(request: MigoHostServiceRequest, reply: MigoHostServiceReply): void {
    const path: string = typeof request['filePath'] === 'string' ? request['filePath'] as string : '';
    const extension: string = extensionOf(path);
    if (path.length === 0 || !fileIo.accessSync(path)) {
      reply.fail('file not found');
      return;
    }
    const video: boolean = VIDEO_EXTENSIONS.includes(extension);
    // Named after the file content saved, as a desktop's Pictures folder names it.
    const base: string = path.substring(path.lastIndexOf('/') + 1);
    const title: string = extension.length > 0 ? base.substring(0, base.length - extension.length - 1) : base;
    const config: photoAccessHelper.PhotoCreationConfig = {
      title: title.length > 0 ? title : undefined,
      fileNameExtension: extension.length > 0 ? extension : 'jpg',
      photoType: video ? photoAccessHelper.PhotoType.VIDEO : photoAccessHelper.PhotoType.IMAGE
    };
    photoAccessHelper.getPhotoAccessHelper(this.context)
      .showAssetsCreationDialog([fileUri.getUriFromPath(path)], [config])
      .then((destinations: string[]) => {
        if (destinations.length === 0) {
          reply.fail(CANCEL);
          return;
        }
        const target: fileIo.File = fileIo.openSync(destinations[0], fileIo.OpenMode.WRITE_ONLY);
        try {
          fileIo.copyFileSync(path, target.fd);
        } finally {
          fileIo.closeSync(target);
        }
        reply.succeed();
      }).catch((e: BusinessError) => {
        reply.fail(reasonOf(e));
      });
  }

  private saveToDisk(request: MigoHostServiceRequest, reply: MigoHostServiceReply): void {
    const path: string = typeof request['filePath'] === 'string' ? request['filePath'] as string : '';
    if (path.length === 0 || !fileIo.accessSync(path)) {
      reply.fail('file not found');
      return;
    }
    const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
    options.newFileNames = [path.substring(path.lastIndexOf('/') + 1)];
    new picker.DocumentViewPicker(this.context).save(options).then((uris: string[]) => {
      if (uris.length === 0) {
        reply.fail(CANCEL);
        return;
      }
      const target: fileIo.File = fileIo.openSync(uris[0], fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
      try {
        fileIo.copyFileSync(path, target.fd);
      } finally {
        fileIo.closeSync(target);
      }
      reply.succeed();
    }).catch((e: BusinessError) => {
      reply.fail(reasonOf(e));
    });
  }

  // ---- compressing ----------------------------------------------------------------------------

  private compress(request: MigoHostServiceRequest, reply: MigoHostServiceReply): void {
    const src: string = typeof request['src'] === 'string' ? request['src'] as string : '';
    if (src.length === 0 || !fileIo.accessSync(src)) {
      reply.fail('file not found');
      return;
    }
    const qualityValue: Object | undefined = request['quality'];
    const quality: number = typeof qualityValue === 'number' ?
      Math.round(Math.max(0, Math.min(100, qualityValue as number))) : 80;
    const dimension = (key: string): number => {
      const value: Object | undefined = request[key];
      return typeof value === 'number' && (value as number) > 0 ? Math.round(value as number) : 0;
    };
    let pixels: image.PixelMap;
    let png: boolean;
    const source: image.ImageSource = image.createImageSource(src);
    try {
      // Whether the picture has alpha is the source's to say: a decoded pixel map is premultiplied RGBA whatever it
      // came from, so asking it made every JPEG a PNG, which ignores the quality (measured on the API 20 emulator).
      const sourceInfo: image.ImageInfo = source.getImageInfoSync();
      png = sourceInfo.mimeType !== 'image/jpeg' && (sourceInfo.alphaType === image.AlphaType.PREMUL ||
        sourceInfo.alphaType === image.AlphaType.UNPREMUL);
      pixels = source.createPixelMapSync();
    } catch (e) {
      source.release();
      reply.fail(reasonOf(e));
      return;
    }
    source.release();
    const info: image.ImageInfo = pixels.getImageInfoSync();
    let width: number = dimension('compressedWidth');
    let height: number = dimension('compressedHeight');
    // One side given keeps the aspect ratio; neither keeps the size.
    if (width > 0 && height === 0) {
      height = Math.round(info.size.height * width / info.size.width);
    } else if (height > 0 && width === 0) {
      width = Math.round(info.size.width * height / info.size.height);
    }
    if (width > 0 && height > 0 && (width !== info.size.width || height !== info.size.height)) {
      pixels.scaleSync(width / info.size.width, height / info.size.height);
    }
    image.createImagePacker().packToData(pixels, { format: png ? 'image/png' : 'image/jpeg', quality: quality })
      .then((bytes: ArrayBuffer) => {
        const output: string = this.stagingPath(png ? 'png' : 'jpg');
        this.write(output, bytes);
        pixels.release();
        reply.succeed({ 'tempFilePath': output });
      }).catch((e: BusinessError) => {
        pixels.release();
        reply.fail(reasonOf(e));
      });
  }

  private write(path: string, bytes: ArrayBuffer): void {
    const file: fileIo.File = fileIo.openSync(path, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY |
    fileIo.OpenMode.TRUNC);
    try {
      fileIo.writeSync(file.fd, bytes);
    } finally {
      fileIo.closeSync(file);
    }
  }

  // ---- previewing -----------------------------------------------------------------------------

  private preview(pages: PreviewPage[], current: number, reply: MigoHostServiceReply): void {
    if (pages.length === 0) {
      reply.fail('parameter error: nothing to preview');
      return;
    }
    let content: ComponentContent<PreviewModel> | null = null;
    const model: PreviewModel = new PreviewModel(pages, Math.min(current, pages.length - 1), () => {
      const shown: ComponentContent<PreviewModel> | null = content;
      content = null;
      if (shown !== null) {
        this.ui.getPromptAction().closeCustomDialog(shown).then(() => {
          shown.dispose();
        }).catch((e: Error) => {
          hilog.error(LOG_DOMAIN, LOG_TAG, 'preview not closed: %{public}s', e.message);
        });
      }
    });
    content = new ComponentContent(this.ui, wrapBuilder(previewBuilder), model);
    this.ui.getPromptAction().openCustomDialog(content, {
      isModal: true,
      autoCancel: false,
      alignment: DialogAlignment.Center,
      maskColor: Color.Black
    }).then(() => {
      reply.succeed();
    }).catch((e: Error) => {
      reply.fail(e.message);
    });
  }
}
