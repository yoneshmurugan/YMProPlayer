// MetadataBridge.h
// ytsplayer
// C-linkage declarations for the TagLib-based metadata extractor.
// Safe to include from the Swift bridging header.

#pragma once

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Extracted metadata for a single FLAC file.
/// All strings are null-terminated UTF-8.
typedef struct {
    char     title[512];
    char     artist[512];
    char     album[512];
    char     albumArtist[512];
    uint32_t trackNumber;
    uint32_t discNumber;
    uint32_t year;
    uint32_t sampleRate;
    uint32_t bitDepth;
    uint32_t channels;
    uint32_t bpm;
    double   duration;          ///< Seconds
    
    char     genre[256];
    char     composer[256];
    char     comment[1024];
    char     publisher[256];
    char     isrc[64];
    
    double   replayGainTrack;   ///< In dB, 0.0 if not present
    double   replayGainAlbum;   ///< In dB, 0.0 if not present

    /// Raw embedded artwork bytes (owned by the caller — must free with ExtractedMetadata_FreeArtwork)
    uint8_t *artworkData;
    size_t   artworkSize;
    char     artworkMimeType[64]; ///< e.g. "image/jpeg"

    /// Extracted lyrics, if available (owned by caller — must free with ExtractedMetadata_FreeArtwork)
    char    *lyricsData;
} ExtractedTrackMetadata;

/// Extract all metadata from a FLAC file at filePath.
/// Returns true on success. On success, caller MUST call ExtractedMetadata_FreeArtwork.
bool ExtractFLACMetadata(const char *filePath, ExtractedTrackMetadata *outMetadata);

/// Callback invoked by TagLib's streaming IOStream bridge to read a byte range.
/// Returns the number of bytes written to outBuffer (0 on EOF, < 0 on I/O error).
typedef int64_t (*MetadataStreamReadCallback)(
    void *context,
    uint64_t offset,
    size_t requestedLength,
    uint8_t *outBuffer
);

/// Extract all metadata from a virtual byte stream (e.g. HTTP Range requests)
/// using virtualFileName (for TagLib extension detection) and totalLength.
/// Returns true on success. On success, caller MUST call ExtractedMetadata_FreeArtwork.
bool ExtractMetadataFromStream(
    const char *virtualFileName,
    uint64_t totalLength,
    MetadataStreamReadCallback readCallback,
    void *callbackContext,
    ExtractedTrackMetadata *outMetadata
);

/// Free the artwork buffer allocated by ExtractFLACMetadata or ExtractMetadataFromStream.
void ExtractedMetadata_FreeArtwork(ExtractedTrackMetadata *metadata);

/// Updates the metadata of a FLAC file on disk using TagLib.
/// Returns true if successful.
bool UpdateFLACMetadata(const char *filePath, const char *title, const char *artist, const char *album, const char *albumArtist, uint32_t year, uint32_t trackNumber, uint32_t discNumber, const char *genre, const char *composer, const char *comment, const char *publisher, const char *isrc, uint32_t bpm);

/// Replaces the embedded artwork of a FLAC file on disk.
/// Returns true if successful.
bool UpdateFLACArtwork(const char *filePath, const uint8_t *imageData, size_t imageSize, const char *mimeType);

/// Embeds lyrics directly into the FLAC file's Vorbis Comment block.
/// Returns true if successful.
bool EmbedLyricsToFLAC(const char *filePath, const char *lyricsText);

#ifdef __cplusplus
}
#endif
