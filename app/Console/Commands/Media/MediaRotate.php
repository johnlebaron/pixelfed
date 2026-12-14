<?php

namespace App\Console\Commands\Media;

use App\Models\Media;
use App\Services\MediaService;
use App\Services\StatusService;
use App\Util\Media\Image;
use App\Util\Media\ImageDriverManager;
use Illuminate\Console\Command;
use Illuminate\Support\Facades\Cache;
use Illuminate\Support\Str;
use Intervention\Image\Encoders\JpegEncoder;
use Intervention\Image\Encoders\PngEncoder;
use Intervention\Image\Encoders\WebpEncoder;

/**
 * Rotate already-processed local photos that were saved sideways (e.g. EXIF
 * orientation lost before the upstream orient() fix).
 *
 * Input: one target per line (file or stdin) or as arguments:
 *
 *   <reference> [degrees] [photo numbers]
 *
 *   https://example.com/p/alice/123456789          90
 *   https://example.com/i/web/post/123456789      270   2,3
 *   https://example.com/storage/m/_v2/.../abc.jpg 180
 *   123456789                                      90      (bare number = post id)
 *   media:987654321                                90
 *
 * Degrees are clockwise and ALWAYS relative to the original file as it was
 * before this command first touched it (a backup is kept). So re-running with a
 * different angle corrects a mistake without extra quality loss, and 0 restores
 * the original orientation.
 */
class MediaRotate extends Command
{
    protected $signature = 'media:rotate
        {targets?* : References (post URL/id, image URL, media:<id>), optionally "ref:degrees"}
        {--file= : Read targets from a file, one per line ("-" for stdin)}
        {--degrees=90 : Default clockwise rotation when a line does not specify one}
        {--dry-run : Show what would change without writing anything}';

    protected $description = 'Rotate previously uploaded local photos (clockwise, relative to the original upload)';

    protected const BACKUP_DIR = 'rotate-backups';

    protected const ROTATABLE = ['image/jpeg', 'image/jpg', 'image/png', 'image/webp'];

    protected int $ok = 0;

    protected int $skipped = 0;

    protected int $failed = 0;

    public function handle(): int
    {
        if (config('filesystems.default') !== 'local') {
            $this->error('Only local media storage is supported (filesystems.default is "'.config('filesystems.default').'").');

            return self::FAILURE;
        }

        $default = $this->normalizeDegrees($this->option('degrees'));
        if ($default === null) {
            $this->error('--degrees must be 0, 90, 180, 270 (or -90).');

            return self::FAILURE;
        }

        $lines = $this->collectLines();
        if (empty($lines)) {
            $this->error('No targets given. Pass references as arguments or use --file=list.txt / --file=-');

            return self::FAILURE;
        }

        $dry = (bool) $this->option('dry-run');
        if ($dry) {
            $this->warn('DRY RUN: nothing will be written.');
        }

        foreach ($lines as $n => $line) {
            $this->processLine($n + 1, $line, $default, $dry);
        }

        $this->newLine();
        $this->info("Done. rotated={$this->ok} skipped={$this->skipped} failed={$this->failed}".($dry ? ' (dry run)' : ''));

        return $this->failed > 0 ? self::FAILURE : self::SUCCESS;
    }

    protected function collectLines(): array
    {
        $raw = [];

        foreach ((array) $this->argument('targets') as $t) {
            // allow "ref:90" shorthand on the command line (but not "media:123")
            if (preg_match('/^(.+?):(-?\d+)$/', $t, $m) && ! preg_match('/^media$/i', $m[1])) {
                $raw[] = $m[1].' '.$m[2];
            } else {
                $raw[] = $t;
            }
        }

        if ($file = $this->option('file')) {
            $contents = $file === '-' ? stream_get_contents(STDIN) : @file_get_contents($file);
            if ($contents === false) {
                $this->error("Could not read {$file}");

                return [];
            }
            $raw = array_merge($raw, preg_split('/\R/', $contents));
        }

        return array_values(array_filter(array_map('trim', $raw), function ($l) {
            return $l !== '' && ! str_starts_with($l, '#');
        }));
    }

    protected function processLine(int $n, string $line, int $default, bool $dry): void
    {
        $parts = preg_split('/\s+/', $line);
        $ref = $parts[0];
        $degrees = isset($parts[1]) ? $this->normalizeDegrees($parts[1]) : $default;
        $photos = isset($parts[2]) ? array_map('intval', explode(',', $parts[2])) : null;

        if ($degrees === null) {
            $this->lineError($n, $line, 'degrees must be 0, 90, 180, 270 (or -90)');

            return;
        }

        $media = $this->resolve($ref, $photos);
        if (is_string($media)) {
            $this->lineError($n, $line, $media);

            return;
        }

        foreach ($media as $m) {
            $this->rotateMedia($m, $degrees, $dry);
        }
    }

    /**
     * @return \Illuminate\Support\Collection<int, Media>|string  media rows, or an error message
     */
    protected function resolve(string $ref, ?array $photos)
    {
        $path = parse_url($ref, PHP_URL_PATH) ?: $ref;

        // media:<id>
        if (preg_match('/^media:(\d+)$/i', $ref, $m)) {
            $media = Media::whereKey($m[1])->get();

            return $media->isEmpty() ? "media {$m[1]} not found" : $media;
        }

        // direct image / thumbnail URL: /storage/<rest> -> public/<rest>
        if (preg_match('#/storage/(.+)$#', $path, $m)) {
            $p = 'public/'.rawurldecode($m[1]);
            $media = Media::where('media_path', $p)->orWhere('thumbnail_path', $p)->get();

            return $media->isEmpty() ? "no media with path {$p}" : $media;
        }

        // post: /p/<user>/<id>, /i/web/post/<id>, or a bare id
        if (preg_match('#/p/[^/]+/(\d+)#', $path, $m)
            || preg_match('#/i/web/post/(\d+)#', $path, $m)
            || preg_match('/^(\d+)$/', $ref, $m)) {
            $all = Media::whereStatusId($m[1])->orderBy('order')->get()->values();
            if ($all->isEmpty()) {
                return "post {$m[1]} not found or has no media";
            }
            if ($photos === null) {
                return $all;
            }
            $picked = collect($photos)->map(fn ($i) => $all->get($i - 1))->filter();
            if ($picked->count() !== count($photos)) {
                return "post {$m[1]} has {$all->count()} photo(s); asked for ".implode(',', $photos);
            }

            return $picked->values();
        }

        return 'unrecognised reference (use a post URL, image URL, post id, or media:<id>)';
    }

    protected function rotateMedia(Media $media, int $degrees, bool $dry): void
    {
        $label = "media {$media->id} (post {$media->status_id})";

        if ($media->remote_media || $media->cdn_url || ! $media->media_path || Str::startsWith($media->media_path, 'http')) {
            $this->markSkipped($label, 'not a locally stored file');

            return;
        }
        if (! in_array($media->mime, self::ROTATABLE)) {
            $this->markSkipped($label, "unsupported type {$media->mime}");

            return;
        }

        $disk = storage_path('app/');
        $current = $disk.$media->media_path;
        $backupDir = $disk.self::BACKUP_DIR.'/'.$media->id;
        $existingBackup = glob($backupDir.'/original.*')[0] ?? null;
        $source = $existingBackup ?? $current;

        if (! is_file($source)) {
            $this->markFailed($label, "file missing: {$source}");

            return;
        }

        $ext = strtolower(pathinfo($media->media_path, PATHINFO_EXTENSION)) ?: 'jpg';
        $dir = trim(dirname($media->media_path), '/');
        $base = preg_replace('/_r\d+-[A-Za-z0-9]{6}$/', '', pathinfo($media->media_path, PATHINFO_FILENAME));
        $newRel = $dir.'/'.$base.'_r'.$degrees.'-'.Str::random(6).'.'.$ext;

        if ($dry) {
            $this->line("  would rotate {$label} {$degrees}° from ".($existingBackup ? 'backup' : 'current file')." -> {$newRel}");
            $this->ok++;

            return;
        }

        try {
            // 1. keep the very first original, never overwritten by later runs
            if (! $existingBackup) {
                if (! is_dir($backupDir) && ! mkdir($backupDir, 0755, true)) {
                    throw new \RuntimeException("cannot create {$backupDir}");
                }
                $existingBackup = $backupDir.'/original.'.$ext;
                if (! copy($current, $existingBackup)) {
                    throw new \RuntimeException('backup copy failed');
                }
                if ($media->thumbnail_path && is_file($disk.$media->thumbnail_path)) {
                    copy($disk.$media->thumbnail_path, $backupDir.'/thumbnail.'.pathinfo($media->thumbnail_path, PATHINFO_EXTENSION));
                }
                file_put_contents($backupDir.'/info.json', json_encode([
                    'media_id' => $media->id,
                    'status_id' => $media->status_id,
                    'media_path' => $media->media_path,
                    'thumbnail_path' => $media->thumbnail_path,
                    'width' => $media->width,
                    'height' => $media->height,
                    'backed_up_at' => now()->toIso8601String(),
                ], JSON_PRETTY_PRINT));
            }

            // 2. rotate from the original and write under a new name (cache-busting)
            $img = ImageDriverManager::createImageManager()->decodePath($existingBackup);

            $profile = null;
            try {
                $profile = $img->profile();
            } catch (\Throwable $e) {
                $profile = null;
            }

            if ($degrees !== 0) {
                $img = $img->rotate($degrees);
            }
            if ($profile !== null) {
                try {
                    $img = $img->setProfile($profile);
                } catch (\Throwable $e) {
                    // colour profile is best-effort, same as the upload pipeline
                }
            }

            // high quality: these files were already compressed once on upload
            $quality = max(90, (int) config_cache('pixelfed.image_quality'));
            $encoder = match ($ext) {
                'png' => new PngEncoder,
                'webp' => new WebpEncoder($quality),
                default => new JpegEncoder($quality),
            };

            if (file_put_contents($disk.$newRel, $img->encode($encoder)->toString()) === false) {
                throw new \RuntimeException("cannot write {$newRel}");
            }

            // 3. point the row at the new file
            $oldRel = $media->media_path;
            $oldThumb = $media->thumbnail_path;
            $media->media_path = $newRel;
            $media->width = $img->width();
            $media->height = $img->height();
            $media->orientation = (new Image)->getAspect($img->width(), $img->height(), false)['orientation'];
            $media->save();

            if ($oldRel !== $newRel && is_file($disk.$oldRel)) {
                unlink($disk.$oldRel);
            }

            // 4. new thumbnail + blurhash via the normal pipeline (also clears status caches)
            (new Image)->resizeThumbnail($media);
            $media->refresh();
            if ($media->thumbnail_path === $oldThumb) {
                $this->warn("  {$label}: thumbnail regeneration did not run, check storage/logs (MediaResizeException)");
            }

            if ($media->status_id) {
                MediaService::del($media->status_id);
                StatusService::del($media->status_id);
                Cache::forget('status:transformer:media:attachments:'.$media->status_id);
                Cache::forget('status:thumb:'.$media->status_id);
            }

            $this->info("  rotated {$label} {$degrees}° -> {$media->width}x{$media->height}");
            $this->ok++;
        } catch (\Throwable $e) {
            $this->markFailed($label, $e->getMessage());
        }
    }

    protected function normalizeDegrees($value): ?int
    {
        if (! is_numeric($value)) {
            return null;
        }
        $d = ((int) $value % 360 + 360) % 360;

        return in_array($d, [0, 90, 180, 270], true) ? $d : null;
    }

    protected function lineError(int $n, string $line, string $msg): void
    {
        $this->error("line {$n} [{$line}]: {$msg}");
        $this->failed++;
    }

    protected function markSkipped(string $label, string $why): void
    {
        $this->warn("  skipped {$label}: {$why}");
        $this->skipped++;
    }

    protected function markFailed(string $label, string $why): void
    {
        $this->error("  failed {$label}: {$why}");
        $this->failed++;
    }
}
