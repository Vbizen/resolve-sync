#include "resolve_aaf_shim.h"

#include <cstdio>
#include <cstring>
#include <string>

#ifdef RESOLVE_SYNC_HAS_AMWA_AAF_SDK
#include "AAF.h"
#include "AAFClassDefUIDs.h"
#include "AAFDataDefs.h"
#include "AAFOperationDefs.h"
#include "AAFResult.h"
#include "AAFSmartPointer.h"
#include "AAFStoredObjectIDs.h"
#include "AAFTypes.h"
#include <codecvt>
#include <locale>
#include <unordered_map>
#endif

namespace {

void write_err(char* buf, size_t cap, const std::string& msg) {
    if (!buf || cap == 0) {
        return;
    }
    std::snprintf(buf, cap, "%s", msg.c_str());
}

bool is_hex_umid(const char* hex) {
    if (!hex || std::strlen(hex) != 64) {
        return false;
    }
    for (size_t i = 0; i < 64; ++i) {
        char c = hex[i];
        bool ok = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
        if (!ok) {
            return false;
        }
    }
    return true;
}

} // namespace

int rsaaf_has_amwa_sdk(void) {
#ifdef RESOLVE_SYNC_HAS_AMWA_AAF_SDK
    return 1;
#else
    return 0;
#endif
}

RsaafStatus rsaaf_validate_timeline(
    const RsaafTimeline* timeline,
    char* err_buf,
    size_t err_cap) {
    if (!timeline) {
        write_err(err_buf, err_cap, "timeline pointer is null");
        return RSAAF_ERR_INVALID_ARG;
    }
    if (!timeline->name || timeline->name[0] == '\0') {
        write_err(err_buf, err_cap, "timeline name is empty");
        return RSAAF_ERR_VALIDATION;
    }
    if (timeline->edit_rate.numerator <= 0 || timeline->edit_rate.denominator <= 0) {
        write_err(err_buf, err_cap, "timeline edit_rate must be strictly positive");
        return RSAAF_ERR_VALIDATION;
    }
    if (timeline->track_count > 0 && !timeline->tracks) {
        write_err(err_buf, err_cap, "timeline tracks pointer is null");
        return RSAAF_ERR_INVALID_ARG;
    }

    for (size_t t = 0; t < timeline->track_count; ++t) {
        const RsaafTrack& tr = timeline->tracks[t];
        if (tr.edit_rate.numerator <= 0 || tr.edit_rate.denominator <= 0) {
            write_err(err_buf, err_cap, "track edit_rate must be strictly positive");
            return RSAAF_ERR_VALIDATION;
        }
        if (tr.segment_count > 0 && !tr.segments) {
            write_err(err_buf, err_cap, "track segments pointer is null");
            return RSAAF_ERR_INVALID_ARG;
        }
        for (size_t s = 0; s < tr.segment_count; ++s) {
            const RsaafSegment& seg = tr.segments[s];
            if (seg.length_units <= 0) {
                write_err(err_buf, err_cap, "segment length_units must be > 0");
                return RSAAF_ERR_VALIDATION;
            }
            if (seg.kind == RSAAF_SEG_CLIP) {
                if (!seg.media_uri || seg.media_uri[0] == '\0') {
                    write_err(err_buf, err_cap, "clip segment missing media_uri");
                    return RSAAF_ERR_VALIDATION;
                }
                if (!is_hex_umid(seg.umid_hex)) {
                    write_err(err_buf, err_cap, "clip segment umid_hex must be 64 hex chars");
                    return RSAAF_ERR_VALIDATION;
                }
            }
        }
    }
    return RSAAF_OK;
}

RsaafStatus rsaaf_export_linked_aaf(
    const RsaafTimeline* timeline,
    const char* out_path,
    char* err_buf,
    size_t err_cap) {
    if (!out_path || out_path[0] == '\0') {
        write_err(err_buf, err_cap, "out_path is empty");
        return RSAAF_ERR_INVALID_ARG;
    }

    RsaafStatus v = rsaaf_validate_timeline(timeline, err_buf, err_cap);
    if (v != RSAAF_OK) {
        return v;
    }

#ifdef RESOLVE_SYNC_HAS_AMWA_AAF_SDK
    auto to_utf16 = [](const char* s) -> std::wstring {
        std::wstring_convert<std::codecvt_utf8<wchar_t>> conv;
        return conv.from_bytes(s ? s : "");
    };

    auto parse_mob_id = [](const char* hex) -> aafMobID_t {
        aafMobID_t id{};
        uint8_t* raw = reinterpret_cast<uint8_t*>(&id);
        for (size_t i = 0; i < 32; ++i) {
            unsigned int byte_val = 0;
            std::sscanf(hex + i * 2, "%2x", &byte_val);
            raw[i] = static_cast<uint8_t>(byte_val);
        }
        return id;
    };

    aafProductIdentification_t prod{};
    std::wstring company = L"ResolveSync";
    std::wstring pname = L"ResolveSync Multicam";
    std::wstring pver = L"0.1.0";
    prod.companyName = const_cast<aafCharacter*>(company.c_str());
    prod.productName = const_cast<aafCharacter*>(pname.c_str());
    prod.productVersionString = const_cast<aafCharacter*>(pver.c_str());

    IAAFFile* raw_file = nullptr;
    std::wstring wpath = to_utf16(out_path);
    HRESULT hr = AAFFileOpenNewModifyEx(
        wpath.c_str(),
        &kAAFFileKind_Aaf4KBinary,
        0,
        &prod,
        &raw_file);
    if (FAILED(hr) || !raw_file) {
        write_err(err_buf, err_cap, "AAFFileOpenNewModifyEx failed");
        return RSAAF_ERR_SDK_FAILURE;
    }
    IAAFSmartPointer<IAAFFile> file;
    file.Attach(raw_file);

    IAAFSmartPointer<IAAFHeader> header;
    IAAFSmartPointer<IAAFDictionary> dict;
    if (FAILED(file->GetHeader(&header)) || FAILED(header->GetDictionary(&dict))) {
        write_err(err_buf, err_cap, "Failed to retrieve AAF header/dictionary");
        file->Close();
        return RSAAF_ERR_SDK_FAILURE;
    }

    IAAFSmartPointer<IAAFDataDef> picture_def;
    IAAFSmartPointer<IAAFDataDef> sound_def;
    dict->LookupDataDef(kAAFDataDef_Picture, &picture_def);
    dict->LookupDataDef(kAAFDataDef_Sound, &sound_def);

    // Create CompositionMob for the synced stacked timeline
    IAAFSmartPointer<IAAFCompositionMob> comp_mob;
    dict->CreateInstance(AUID_AAFCompositionMob, IID_IAAFCompositionMob, reinterpret_cast<void**>(&comp_mob));
    IAAFSmartPointer<IAAFMob> comp_as_mob;
    comp_mob->QueryInterface(IID_IAAFMob, reinterpret_cast<void**>(&comp_as_mob));
    std::wstring wname = to_utf16(timeline->name);
    comp_as_mob->SetName(wname.c_str());
    header->AddMob(comp_as_mob);

    // Track created MasterMobs keyed by UMID so shared clips reuse the same MasterMob/SourceMob
    std::unordered_map<std::string, aafMobID_t> master_mobs;

    for (size_t t = 0; t < timeline->track_count; ++t) {
        const RsaafTrack& tr = timeline->tracks[t];
        IAAFSmartPointer<IAAFDataDef> data_def = tr.is_video ? picture_def : sound_def;
        aafRational_t rate{tr.edit_rate.numerator, tr.edit_rate.denominator};

        IAAFSmartPointer<IAAFSequence> seq;
        dict->CreateInstance(AUID_AAFSequence, IID_IAAFSequence, reinterpret_cast<void**>(&seq));
        seq->Initialize(data_def);

        for (size_t s = 0; s < tr.segment_count; ++s) {
            const RsaafSegment& seg = tr.segments[s];
            if (seg.kind == RSAAF_SEG_FILLER) {
                IAAFSmartPointer<IAAFFiller> filler;
                dict->CreateInstance(AUID_AAFFiller, IID_IAAFFiller, reinterpret_cast<void**>(&filler));
                filler->Initialize(data_def, seg.length_units);
                IAAFSmartPointer<IAAFComponent> comp;
                filler->QueryInterface(IID_IAAFComponent, reinterpret_cast<void**>(&comp));
                seq->AppendComponent(comp);
            } else {
                std::string key(seg.umid_hex);
                aafMobID_t master_id = parse_mob_id(seg.umid_hex);
                if (master_mobs.find(key) == master_mobs.end()) {
                    // Create SourceMob with NetworkLocator pointing to external file:// URI
                    IAAFSmartPointer<IAAFSourceMob> src_mob;
                    dict->CreateInstance(AUID_AAFSourceMob, IID_IAAFSourceMob, reinterpret_cast<void**>(&src_mob));
                    IAAFSmartPointer<IAAFEssenceDescriptor> desc;
                    if (tr.is_video) {
                        dict->CreateInstance(AUID_AAFCDCIDescriptor, IID_IAAFEssenceDescriptor, reinterpret_cast<void**>(&desc));
                    } else {
                        dict->CreateInstance(AUID_AAFPCMDescriptor, IID_IAAFEssenceDescriptor, reinterpret_cast<void**>(&desc));
                    }
                    IAAFSmartPointer<IAAFNetworkLocator> loc;
                    dict->CreateInstance(AUID_AAFNetworkLocator, IID_IAAFNetworkLocator, reinterpret_cast<void**>(&loc));
                    std::wstring wuri = to_utf16(seg.media_uri);
                    loc->Initialize();
                    IAAFSmartPointer<IAAFLocator> base_loc;
                    loc->QueryInterface(IID_IAAFLocator, reinterpret_cast<void**>(&base_loc));
                    base_loc->SetPath(wuri.c_str());
                    desc->AppendLocator(base_loc);
                    src_mob->SetEssenceDescriptor(desc);

                    IAAFSmartPointer<IAAFMob> src_as_mob;
                    src_mob->QueryInterface(IID_IAAFMob, reinterpret_cast<void**>(&src_as_mob));
                    std::wstring cname = to_utf16(seg.clip_name);
                    src_as_mob->SetName(cname.c_str());
                    header->AddMob(src_as_mob);

                    // Create MasterMob referencing SourceMob
                    IAAFSmartPointer<IAAFMasterMob> m_mob;
                    dict->CreateInstance(AUID_AAFMasterMob, IID_IAAFMasterMob, reinterpret_cast<void**>(&m_mob));
                    m_mob->Initialize();
                    IAAFSmartPointer<IAAFMob> m_as_mob;
                    m_mob->QueryInterface(IID_IAAFMob, reinterpret_cast<void**>(&m_as_mob));
                    m_as_mob->SetMobID(master_id);
                    m_as_mob->SetName(cname.c_str());
                    header->AddMob(m_as_mob);
                    master_mobs[key] = master_id;
                }

                aafSourceRef_t sref{};
                sref.sourceID = master_id;
                sref.sourceSlotID = 1;
                sref.startTime = seg.source_start_units;

                IAAFSmartPointer<IAAFSourceClip> sclip;
                dict->CreateInstance(AUID_AAFSourceClip, IID_IAAFSourceClip, reinterpret_cast<void**>(&sclip));
                sclip->Initialize(data_def, seg.length_units, sref);
                IAAFSmartPointer<IAAFComponent> comp;
                sclip->QueryInterface(IID_IAAFComponent, reinterpret_cast<void**>(&comp));
                seq->AppendComponent(comp);
            }
        }

        IAAFSmartPointer<IAAFSegment> seq_seg;
        seq->QueryInterface(IID_IAAFSegment, reinterpret_cast<void**>(&seq_seg));
        IAAFSmartPointer<IAAFTimelineMobSlot> slot;
        std::wstring tname = to_utf16(tr.name);
        comp_as_mob->AppendNewTimelineSlot(rate, seq_seg, tr.slot_id, tname.c_str(), 0, &slot);
    }

    if (FAILED(file->Save()) || FAILED(file->Close())) {
        write_err(err_buf, err_cap, "AAF file Save/Close failed");
        return RSAAF_ERR_SDK_FAILURE;
    }
    return RSAAF_OK;
#else
    write_err(
        err_buf,
        err_cap,
        "AMWA AAF SDK not linked; rebuild native/aaf-shim with -DAMWA_AAF_SDK_ROOT=/path/to/AAF-devel");
    return RSAAF_ERR_SDK_NOT_LINKED;
#endif
}
