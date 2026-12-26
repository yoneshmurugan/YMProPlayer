// MetadataBridge.cpp
// ytsplayer
//
// TagLib-based FLAC metadata extractor.
// Extracts: title, artist, album, albumArtist, trackNumber, discNumber,
//           year, sampleRate, bitDepth, channels, duration, embedded artwork.

#include "MetadataBridge.h"

#include <taglib/fileref.h>
#include <taglib/flacfile.h>
#include <taglib/mpegfile.h>
#include <taglib/id3v2tag.h>
#include <taglib/attachedpictureframe.h>
#include <taglib/unsynchronizedlyricsframe.h>
#include <taglib/mp4file.h>
#include <taglib/mp4tag.h>
#include <taglib/mp4properties.h>
#include <taglib/wavfile.h>
#include <taglib/wavproperties.h>
#include <taglib/aifffile.h>
#include <taglib/aiffproperties.h>
#include <taglib/xiphcomment.h>
#include <taglib/flacpicture.h>
#include <taglib/tstring.h>
#include <taglib/tpropertymap.h>
#include <taglib/tiostream.h>

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <cstdlib>
#include <limits>
#include <list>
#include <string>
#include <unordered_map>
#include <vector>

static void copyTag(const TagLib::String &src, char *dst, size_t maxLen) {
    if (src.isEmpty()) { dst[0] = '\0'; return; }
    std::string utf8 = src.to8Bit(true);
    size_t len = utf8.size() < maxLen - 1 ? utf8.size() : maxLen - 1;
    memcpy(dst, utf8.data(), len);
    dst[len] = '\0';
}

static uint32_t tagUInt(const TagLib::PropertyMap &props, const char *key) {
    if (!props.contains(key)) return 0;
    auto &vals = props[key];
    if (vals.isEmpty()) return 0;
    return static_cast<uint32_t>(vals.front().toInt());
}

static char *extractID3v2Lyrics(TagLib::ID3v2::Tag *id3v2Tag) {
    if (!id3v2Tag) return nullptr;
    const auto &frames = id3v2Tag->frameListMap()["USLT"];
    for (auto *frame : frames) {
        if (auto *uslt = dynamic_cast<TagLib::ID3v2::UnsynchronizedLyricsFrame*>(frame)) {
            std::string lyricsStr = uslt->text().to8Bit(true);
            if (!lyricsStr.empty()) {
                return strdup(lyricsStr.c_str());
            }
        }
    }
    return nullptr;
}

static bool extractID3v2Artwork(TagLib::ID3v2::Tag *id3v2Tag, ExtractedTrackMetadata *out) {
    if (!id3v2Tag || !out) return false;
    const auto &frames = id3v2Tag->frameListMap()["APIC"];
    TagLib::ID3v2::AttachedPictureFrame *chosen = nullptr;
    for (auto *frame : frames) {
        if (auto *pic = dynamic_cast<TagLib::ID3v2::AttachedPictureFrame*>(frame)) {
            if (!pic->picture().isEmpty()) {
                if (!chosen || pic->type() == TagLib::ID3v2::AttachedPictureFrame::FrontCover) {
                    chosen = pic;
                    if (pic->type() == TagLib::ID3v2::AttachedPictureFrame::FrontCover) {
                        break;
                    }
                }
            }
        }
    }
    if (!chosen) return false;

    out->artworkSize = chosen->picture().size();
    out->artworkData = (uint8_t *)malloc(out->artworkSize);
    if (!out->artworkData) {
        out->artworkSize = 0;
        return false;
    }
    memcpy(out->artworkData, chosen->picture().data(), out->artworkSize);
    copyTag(chosen->mimeType(), out->artworkMimeType, sizeof(out->artworkMimeType));
    return true;
}

namespace {

class CallbackRangeIOStream final : public TagLib::IOStream {
public:
    static constexpr uint64_t kChunkSize = 64ULL * 1024ULL;
    static constexpr size_t kMaxCachedChunks = 64; // ~4 MB bounded LRU chunk cache

    CallbackRangeIOStream(const char *virtualFileName,
                          uint64_t totalLength,
                          MetadataStreamReadCallback readCallback,
                          void *callbackContext)
        : m_virtualFileName(virtualFileName ? virtualFileName : ""),
          m_totalLength(totalLength),
          m_offset(0),
          m_readCallback(readCallback),
          m_callbackContext(callbackContext),
          m_hasError(false) {}

    ~CallbackRangeIOStream() override = default;

    TagLib::FileName name() const override {
        return m_virtualFileName.c_str();
    }

    TagLib::ByteVector readBlock(size_t length) override {
        if (length == 0 || m_hasError || m_offset >= m_totalLength) {
            return TagLib::ByteVector();
        }

        const uint64_t available = m_totalLength - m_offset;
        const uint64_t clamped64 = std::min<uint64_t>(
            std::min<uint64_t>(length, available),
            static_cast<uint64_t>(std::numeric_limits<unsigned int>::max())
        );
        const size_t clampedLength = static_cast<size_t>(clamped64);
        if (clampedLength == 0) {
            return TagLib::ByteVector();
        }

        std::vector<char> buffer;
        buffer.reserve(std::min<size_t>(clampedLength, 4ULL * 1024ULL * 1024ULL));

        while (buffer.size() < clampedLength) {
            const uint64_t chunkIndex = m_offset / kChunkSize;
            const size_t chunkOffset = static_cast<size_t>(m_offset % kChunkSize);
            const std::vector<uint8_t> *chunk = getOrFetchChunk(chunkIndex);
            if (m_hasError) {
                return TagLib::ByteVector();
            }
            if (!chunk || chunkOffset >= chunk->size()) {
                break;
            }

            const size_t remainingNeeded = clampedLength - buffer.size();
            const size_t availableInChunk = chunk->size() - chunkOffset;
            const size_t copyLen = std::min(remainingNeeded, availableInChunk);

            const char *src = reinterpret_cast<const char *>(chunk->data() + chunkOffset);
            buffer.insert(buffer.end(), src, src + copyLen);
            m_offset += copyLen;
        }

        if (buffer.empty()) {
            return TagLib::ByteVector();
        }

        return TagLib::ByteVector(buffer.data(), static_cast<unsigned int>(buffer.size()));
    }

    void writeBlock(const TagLib::ByteVector &) override {}
    void insert(const TagLib::ByteVector &, TagLib::offset_t, size_t) override {}
    void removeBlock(TagLib::offset_t, size_t) override {}
    void truncate(TagLib::offset_t) override {}

    bool readOnly() const override {
        return true;
    }

    bool isOpen() const override {
        return true;
    }

    void seek(TagLib::offset_t offset, Position p = Beginning) override {
        __int128 base = 0;
        switch (p) {
            case Beginning:
                base = 0;
                break;
            case Current:
                base = static_cast<__int128>(m_offset);
                break;
            case End:
                base = static_cast<__int128>(m_totalLength);
                break;
        }

        const __int128 target = base + static_cast<__int128>(offset);
        if (target <= 0) {
            m_offset = 0;
        } else if (target >= static_cast<__int128>(m_totalLength)) {
            m_offset = m_totalLength;
        } else {
            m_offset = static_cast<uint64_t>(target);
        }
    }

    void clear() override {
        TagLib::IOStream::clear();
    }

    TagLib::offset_t tell() const override {
        return static_cast<TagLib::offset_t>(std::min<uint64_t>(
            m_offset,
            static_cast<uint64_t>(std::numeric_limits<TagLib::offset_t>::max())
        ));
    }

    TagLib::offset_t length() override {
        return static_cast<TagLib::offset_t>(std::min<uint64_t>(
            m_totalLength,
            static_cast<uint64_t>(std::numeric_limits<TagLib::offset_t>::max())
        ));
    }

    bool hasError() const {
        return m_hasError;
    }

private:
    struct CacheEntry {
        std::vector<uint8_t> data;
        std::list<uint64_t>::iterator lruIt;
    };

    const std::vector<uint8_t> *getOrFetchChunk(uint64_t chunkIndex) {
        auto it = m_chunkCache.find(chunkIndex);
        if (it != m_chunkCache.end()) {
            m_lruOrder.splice(m_lruOrder.begin(), m_lruOrder, it->second.lruIt);
            return &it->second.data;
        }

        if (!m_readCallback || m_hasError) {
            return nullptr;
        }

        if (chunkIndex > std::numeric_limits<uint64_t>::max() / kChunkSize) {
            return nullptr;
        }

        const uint64_t chunkStart = chunkIndex * kChunkSize;
        if (chunkStart >= m_totalLength) {
            return nullptr;
        }

        const uint64_t remaining = m_totalLength - chunkStart;
        const size_t expectedLength = static_cast<size_t>(std::min<uint64_t>(kChunkSize, remaining));
        std::vector<uint8_t> chunkData(expectedLength);

        size_t totalRead = 0;
        while (totalRead < expectedLength) {
            const size_t toRequest = expectedLength - totalRead;
            const int64_t bytesRead = m_readCallback(
                m_callbackContext,
                chunkStart + totalRead,
                toRequest,
                chunkData.data() + totalRead
            );
            if (bytesRead < 0 || static_cast<uint64_t>(bytesRead) > toRequest) {
                m_hasError = true;
                return nullptr;
            }
            if (bytesRead == 0) {
                break;
            }
            totalRead += static_cast<size_t>(bytesRead);
        }

        if (totalRead == 0) {
            return nullptr;
        }
        chunkData.resize(totalRead);

        if (m_chunkCache.size() >= kMaxCachedChunks && !m_lruOrder.empty()) {
            const uint64_t oldestKey = m_lruOrder.back();
            m_lruOrder.pop_back();
            m_chunkCache.erase(oldestKey);
        }

        m_lruOrder.push_front(chunkIndex);
        auto [insertedIt, inserted] = m_chunkCache.emplace(
            chunkIndex,
            CacheEntry{std::move(chunkData), m_lruOrder.begin()}
        );
        (void)inserted;
        return &insertedIt->second.data;
    }

    std::string m_virtualFileName;
    uint64_t m_totalLength;
    uint64_t m_offset;
    MetadataStreamReadCallback m_readCallback;
    void *m_callbackContext;
    bool m_hasError;
    std::unordered_map<uint64_t, CacheEntry> m_chunkCache;
    std::list<uint64_t> m_lruOrder;
};

} // namespace

static bool extractFromFileRef(TagLib::FileRef &fileRef, ExtractedTrackMetadata *out) {
    if (!out || fileRef.isNull() || !fileRef.file() || !fileRef.file()->isValid()) return false;
    
    TagLib::File *file = fileRef.file();

    // ── Audio properties ───────────────────────────────────────────────────
    if (auto *props = file->audioProperties()) {
        out->sampleRate = static_cast<uint32_t>(props->sampleRate());
        out->channels   = static_cast<uint32_t>(props->channels());
        const int lengthMs = props->lengthInMilliseconds();
        out->duration   = lengthMs > 0
            ? static_cast<double>(lengthMs) / 1000.0
            : static_cast<double>(props->lengthInSeconds());
        out->bitDepth   = 16; // default fallback
        
        if (auto *flacFile = dynamic_cast<TagLib::FLAC::File*>(file)) {
            if (auto *flacProps = flacFile->audioProperties()) {
                if (flacProps->bitsPerSample() > 0) {
                    out->bitDepth = static_cast<uint32_t>(flacProps->bitsPerSample());
                }
            }
        } else if (auto *mp4Props = dynamic_cast<TagLib::MP4::Properties*>(props)) {
            if (mp4Props->bitsPerSample() > 0) {
                out->bitDepth = static_cast<uint32_t>(mp4Props->bitsPerSample());
            }
        } else if (auto *wavProps = dynamic_cast<TagLib::RIFF::WAV::Properties*>(props)) {
            if (wavProps->bitsPerSample() > 0) {
                out->bitDepth = static_cast<uint32_t>(wavProps->bitsPerSample());
            }
        } else if (auto *aiffProps = dynamic_cast<TagLib::RIFF::AIFF::Properties*>(props)) {
            if (aiffProps->bitsPerSample() > 0) {
                out->bitDepth = static_cast<uint32_t>(aiffProps->bitsPerSample());
            }
        }
    }

    // ── Tags — prefer PropertyMap for universal, case-insensitive extraction ──
    TagLib::PropertyMap pm = file->properties();
    if (pm.contains("TITLE") && !pm["TITLE"].isEmpty())             copyTag(pm["TITLE"].front(),       out->title,  sizeof(out->title));
    if (pm.contains("ARTIST") && !pm["ARTIST"].isEmpty())           copyTag(pm["ARTIST"].front(),      out->artist, sizeof(out->artist));
    if (pm.contains("ALBUM") && !pm["ALBUM"].isEmpty())             copyTag(pm["ALBUM"].front(),       out->album,  sizeof(out->album));
    if (pm.contains("ALBUMARTIST") && !pm["ALBUMARTIST"].isEmpty()) copyTag(pm["ALBUMARTIST"].front(), out->albumArtist, sizeof(out->albumArtist));
    else if (pm.contains("ALBUM ARTIST") && !pm["ALBUM ARTIST"].isEmpty()) copyTag(pm["ALBUM ARTIST"].front(), out->albumArtist, sizeof(out->albumArtist));
    
    if (pm.contains("GENRE") && !pm["GENRE"].isEmpty())             copyTag(pm["GENRE"].front(),       out->genre, sizeof(out->genre));
    if (pm.contains("COMPOSER") && !pm["COMPOSER"].isEmpty())       copyTag(pm["COMPOSER"].front(),    out->composer, sizeof(out->composer));
    if (pm.contains("COMMENT") && !pm["COMMENT"].isEmpty())         copyTag(pm["COMMENT"].front(),     out->comment, sizeof(out->comment));
    if (pm.contains("PUBLISHER") && !pm["PUBLISHER"].isEmpty())     copyTag(pm["PUBLISHER"].front(),   out->publisher, sizeof(out->publisher));
    if (pm.contains("ISRC") && !pm["ISRC"].isEmpty())               copyTag(pm["ISRC"].front(),        out->isrc, sizeof(out->isrc));
    out->bpm = tagUInt(pm, "BPM");

    auto extractGain = [](const TagLib::String &str) -> double {
        std::string s = str.to8Bit(true);
        try {
            size_t idx = 0;
            double val = std::stod(s, &idx);
            return val;
        } catch(...) { return 0.0; }
    };

    if (pm.contains("REPLAYGAIN_TRACK_GAIN") && !pm["REPLAYGAIN_TRACK_GAIN"].isEmpty()) {
        out->replayGainTrack = extractGain(pm["REPLAYGAIN_TRACK_GAIN"].front());
    }
    if (pm.contains("REPLAYGAIN_ALBUM_GAIN") && !pm["REPLAYGAIN_ALBUM_GAIN"].isEmpty()) {
        out->replayGainAlbum = extractGain(pm["REPLAYGAIN_ALBUM_GAIN"].front());
    }
    
    out->trackNumber = tagUInt(pm, "TRACKNUMBER");
    out->discNumber  = tagUInt(pm, "DISCNUMBER");
    out->year        = tagUInt(pm, "DATE"); // TagLib exposes Year as DATE in PropertyMap
    if (out->year == 0) out->year = tagUInt(pm, "YEAR");

    if (pm.contains("LYRICS") && !pm["LYRICS"].isEmpty()) {
        std::string lyricsStr = pm["LYRICS"].front().to8Bit(true);
        if (!lyricsStr.empty()) {
            out->lyricsData = strdup(lyricsStr.c_str());
        }
    } else if (pm.contains("UNSYNCEDLYRICS") && !pm["UNSYNCEDLYRICS"].isEmpty()) {
        std::string lyricsStr = pm["UNSYNCEDLYRICS"].front().to8Bit(true);
        if (!lyricsStr.empty()) {
            out->lyricsData = strdup(lyricsStr.c_str());
        }
    }

    // Check PropertyMap keys with descriptions like "LYRICS:<desc>" before format-specific fallbacks
    if (!out->lyricsData) {
        for (const auto &entry : pm) {
            std::string key = entry.first.upper().to8Bit(true);
            if ((key.rfind("LYRICS:", 0) == 0 || key.rfind("UNSYNCEDLYRICS:", 0) == 0) && !entry.second.isEmpty()) {
                std::string lyricsStr = entry.second.front().to8Bit(true);
                if (!lyricsStr.empty()) {
                    out->lyricsData = strdup(lyricsStr.c_str());
                    break;
                }
            }
        }
    }

    // Direct format-specific lyrics fallbacks (ID3v2 USLT, MP4 ©lyr)
    if (!out->lyricsData) {
        if (auto *mpegFile = dynamic_cast<TagLib::MPEG::File*>(file)) {
            if (mpegFile->hasID3v2Tag()) {
                out->lyricsData = extractID3v2Lyrics(mpegFile->ID3v2Tag());
            }
        } else if (auto *flacFile = dynamic_cast<TagLib::FLAC::File*>(file)) {
            if (flacFile->hasID3v2Tag()) {
                out->lyricsData = extractID3v2Lyrics(flacFile->ID3v2Tag());
            }
        } else if (auto *wavFile = dynamic_cast<TagLib::RIFF::WAV::File*>(file)) {
            if (wavFile->hasID3v2Tag()) {
                out->lyricsData = extractID3v2Lyrics(wavFile->ID3v2Tag());
            }
        } else if (auto *aiffFile = dynamic_cast<TagLib::RIFF::AIFF::File*>(file)) {
            if (aiffFile->hasID3v2Tag()) {
                out->lyricsData = extractID3v2Lyrics(aiffFile->tag());
            }
        } else if (auto *mp4File = dynamic_cast<TagLib::MP4::File*>(file)) {
            if (auto *mp4Tag = mp4File->tag()) {
                const TagLib::String lyrKey("\xa9lyr", TagLib::String::Latin1);
                if (mp4Tag->contains(lyrKey)) {
                    TagLib::StringList list = mp4Tag->item(lyrKey).toStringList();
                    if (!list.isEmpty()) {
                        std::string lyricsStr = list.toString("\n").to8Bit(true);
                        if (!lyricsStr.empty()) {
                            out->lyricsData = strdup(lyricsStr.c_str());
                        }
                    }
                }
            }
        }
    }

    // ── Fallback to basic tag() if properties failed ───────────────────────
    auto *tag = file->tag();
    if (tag) {
        if (out->title[0] == '\0')  copyTag(tag->title(),  out->title,  sizeof(out->title));
        if (out->artist[0] == '\0') copyTag(tag->artist(), out->artist, sizeof(out->artist));
        if (out->album[0] == '\0')  copyTag(tag->album(),  out->album,  sizeof(out->album));
        if (out->comment[0] == '\0') copyTag(tag->comment(), out->comment, sizeof(out->comment));
        if (out->genre[0] == '\0')   copyTag(tag->genre(), out->genre, sizeof(out->genre));
        if (out->trackNumber == 0)  out->trackNumber = static_cast<uint32_t>(tag->track());
        if (out->year == 0)         out->year = static_cast<uint32_t>(tag->year());
    }

    // ── Embedded Artwork Extraction ────────────────────────────────────────

    // 1. Try FLAC (picture blocks exist independently of Xiph comments; fall back to FLAC ID3v2 APIC)
    if (auto *flacFile = dynamic_cast<TagLib::FLAC::File*>(file)) {
        auto pictures = flacFile->pictureList();
        TagLib::FLAC::Picture *chosen = nullptr;
        for (auto *pic : pictures) {
            if (pic && !pic->data().isEmpty()) {
                if (!chosen || pic->type() == TagLib::FLAC::Picture::FrontCover) {
                    chosen = pic;
                    if (pic->type() == TagLib::FLAC::Picture::FrontCover) {
                        break;
                    }
                }
            }
        }
        if (chosen) {
            out->artworkSize = chosen->data().size();
            out->artworkData = (uint8_t *)malloc(out->artworkSize);
            if (out->artworkData) {
                memcpy(out->artworkData, chosen->data().data(), out->artworkSize);
                copyTag(chosen->mimeType(), out->artworkMimeType, sizeof(out->artworkMimeType));
                return true;
            }
            out->artworkSize = 0;
        }
        if (flacFile->hasID3v2Tag() && extractID3v2Artwork(flacFile->ID3v2Tag(), out)) {
            return true;
        }
    }
    
    // 2. Try ID3v2 (MP3/WAV/AIFF)
    if (auto *mpegFile = dynamic_cast<TagLib::MPEG::File*>(file)) {
        if (mpegFile->hasID3v2Tag() && extractID3v2Artwork(mpegFile->ID3v2Tag(), out)) {
            return true;
        }
    }
    if (auto *wavFile = dynamic_cast<TagLib::RIFF::WAV::File*>(file)) {
        if (wavFile->hasID3v2Tag() && extractID3v2Artwork(wavFile->ID3v2Tag(), out)) {
            return true;
        }
    }
    if (auto *aiffFile = dynamic_cast<TagLib::RIFF::AIFF::File*>(file)) {
        if (aiffFile->hasID3v2Tag() && extractID3v2Artwork(aiffFile->tag(), out)) {
            return true;
        }
    }

    // 3. Try MP4/M4A/ALAC/AAC
    if (auto *mp4File = dynamic_cast<TagLib::MP4::File*>(file)) {
        if (auto *mp4Tag = mp4File->tag()) {
            if (mp4Tag->itemMap().contains("covr")) {
                auto covrList = mp4Tag->itemMap()["covr"].toCoverArtList();
                for (const auto &covr : covrList) {
                    if (!covr.data().isEmpty()) {
                        out->artworkSize = covr.data().size();
                        out->artworkData = (uint8_t *)malloc(out->artworkSize);
                        if (out->artworkData) {
                            memcpy(out->artworkData, covr.data().data(), out->artworkSize);
                            if (covr.format() == TagLib::MP4::CoverArt::JPEG) {
                                strcpy(out->artworkMimeType, "image/jpeg");
                            } else if (covr.format() == TagLib::MP4::CoverArt::PNG) {
                                strcpy(out->artworkMimeType, "image/png");
                            }
                            return true;
                        }
                        out->artworkSize = 0;
                        break;
                    }
                }
            }
        }
    }

    return true;
}

extern "C" bool ExtractFLACMetadata(const char *filePath, ExtractedTrackMetadata *out) {
    if (!out) return false;
    memset(out, 0, sizeof(*out));
    if (!filePath || filePath[0] == '\0') return false;

    TagLib::FileRef fileRef(filePath);
    return extractFromFileRef(fileRef, out);
}

extern "C" bool ExtractMetadataFromStream(
    const char *virtualFileName,
    uint64_t totalLength,
    MetadataStreamReadCallback readCallback,
    void *callbackContext,
    ExtractedTrackMetadata *outMetadata
) {
    if (!outMetadata) return false;
    memset(outMetadata, 0, sizeof(*outMetadata));

    if (!virtualFileName || virtualFileName[0] == '\0' || totalLength == 0 || !readCallback) {
        return false;
    }

    CallbackRangeIOStream stream(virtualFileName, totalLength, readCallback, callbackContext);
    TagLib::FileRef fileRef(&stream, true, TagLib::AudioProperties::Average);
    if (!extractFromFileRef(fileRef, outMetadata) || stream.hasError()) {
        ExtractedMetadata_FreeArtwork(outMetadata);
        memset(outMetadata, 0, sizeof(*outMetadata));
        return false;
    }
    return true;
}

extern "C" void ExtractedMetadata_FreeArtwork(ExtractedTrackMetadata *metadata) {
    if (!metadata) return;
    free(metadata->artworkData);
    metadata->artworkData = nullptr;
    metadata->artworkSize = 0;
    
    if (metadata->lyricsData) {
        free(metadata->lyricsData);
        metadata->lyricsData = nullptr;
    }
}

extern "C" bool EmbedLyricsToFLAC(const char *filePath, const char *lyricsText) {
    if (!filePath || !lyricsText) return false;
    
    TagLib::FLAC::File file(filePath, false, TagLib::AudioProperties::Average);
    if (!file.isValid()) return false;
    
    // Use XiphComment for FLAC
    TagLib::Ogg::XiphComment *comment = file.xiphComment(true);
    if (!comment) return false;
    
    TagLib::String lyricsString(lyricsText, TagLib::String::UTF8);
    
    // First remove any old lyrics
    comment->removeFields("LYRICS");
    comment->removeFields("UNSYNCEDLYRICS");
    
    // Add new lyrics
    comment->addField("LYRICS", lyricsString);
    
    return file.save();
}

extern "C" bool UpdateFLACMetadata(const char *filePath, const char *title, const char *artist, const char *album, const char *albumArtist, uint32_t year, uint32_t trackNumber, uint32_t discNumber, const char *genre, const char *composer, const char *comment, const char *publisher, const char *isrc, uint32_t bpm) {
    if (!filePath) return false;
    
    TagLib::FileRef fileRef(filePath, false, TagLib::AudioProperties::Average);
    if (fileRef.isNull() || !fileRef.file() || !fileRef.file()->isValid()) return false;
    
    TagLib::Tag *tag = fileRef.tag();
    if (!tag) return false;

    auto isNonEmpty = [](const char *s) -> bool {
        return s != nullptr && s[0] != '\0';
    };

    // For non-FLAC formats (MP3/M4A/WAV/AIFF), update extended keys via PropertyMap
    // before applying the core Tag fields so standard tags take precedence.
    if (!dynamic_cast<TagLib::FLAC::File*>(fileRef.file())) {
        TagLib::PropertyMap pm = fileRef.file()->properties();
        auto setOrEraseProp = [&](const char *key, const char *val) {
            if (isNonEmpty(val)) {
                pm.replace(key, TagLib::StringList(TagLib::String(val, TagLib::String::UTF8)));
            } else {
                pm.erase(key);
            }
        };
        setOrEraseProp("ALBUMARTIST", albumArtist);
        setOrEraseProp("COMPOSER", composer);
        setOrEraseProp("PUBLISHER", publisher);
        setOrEraseProp("ISRC", isrc);
        if (bpm > 0) {
            pm.replace("BPM", TagLib::StringList(TagLib::String(std::to_string(bpm), TagLib::String::UTF8)));
        } else {
            pm.erase("BPM");
        }
        if (discNumber > 0) {
            pm.replace("DISCNUMBER", TagLib::StringList(TagLib::String(std::to_string(discNumber), TagLib::String::UTF8)));
        }
        fileRef.file()->setProperties(pm);
    }
    
    if (title) tag->setTitle(TagLib::String(title, TagLib::String::UTF8));
    if (artist) tag->setArtist(TagLib::String(artist, TagLib::String::UTF8));
    if (album) tag->setAlbum(TagLib::String(album, TagLib::String::UTF8));
    tag->setGenre(isNonEmpty(genre) ? TagLib::String(genre, TagLib::String::UTF8) : TagLib::String());
    tag->setComment(isNonEmpty(comment) ? TagLib::String(comment, TagLib::String::UTF8) : TagLib::String());
    tag->setYear(year);
    tag->setTrack(trackNumber);
    
    // For AlbumArtist and DiscNumber, we need format-specific tags.
    // Assuming FLAC for now since YM Pro is FLAC-focused.
    if (auto *flacFile = dynamic_cast<TagLib::FLAC::File*>(fileRef.file())) {
        TagLib::Ogg::XiphComment *xiph = flacFile->xiphComment(true);
        if (xiph) {
            auto setOrRemoveXiph = [&](const char *key, const char *val) {
                xiph->removeFields(key);
                if (isNonEmpty(val)) {
                    xiph->addField(key, TagLib::String(val, TagLib::String::UTF8));
                }
            };
            setOrRemoveXiph("ALBUMARTIST", albumArtist);
            if (discNumber > 0) {
                xiph->removeFields("DISCNUMBER");
                xiph->addField("DISCNUMBER", TagLib::String(std::to_string(discNumber), TagLib::String::UTF8));
            }
            setOrRemoveXiph("COMPOSER", composer);
            setOrRemoveXiph("PUBLISHER", publisher);
            setOrRemoveXiph("ISRC", isrc);
            xiph->removeFields("BPM");
            if (bpm > 0) {
                xiph->addField("BPM", TagLib::String(std::to_string(bpm), TagLib::String::UTF8));
            }
        }
    }
    
    return fileRef.save();
}

extern "C" bool UpdateFLACArtwork(const char *filePath, const uint8_t *imageData, size_t imageSize, const char *mimeType) {
    if (!filePath || !imageData || imageSize == 0 || !mimeType) return false;
    
    TagLib::FLAC::File file(filePath);
    if (!file.isValid()) return false;
    
    // Remove existing pictures to avoid duplicates
    file.removePictures();
    
    // Create new picture
    TagLib::FLAC::Picture *picture = new TagLib::FLAC::Picture();
    picture->setData(TagLib::ByteVector((const char *)imageData, (unsigned int)imageSize));
    picture->setType(TagLib::FLAC::Picture::FrontCover);
    picture->setMimeType(TagLib::String(mimeType, TagLib::String::UTF8));
    
    file.addPicture(picture);
    
    return file.save();
}
