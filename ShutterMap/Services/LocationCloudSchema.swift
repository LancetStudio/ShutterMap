import CloudKit
import Foundation

/// All ShutterMap devices write the same private location records.
enum LocationCloudSchema {
    static let containerID = AppIdentity.iCloudContainerID
    static let zoneName = AppIdentity.cloudLocationZoneName
    static let zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)
    static let establishedRecordName = "shuttermap-v2-zone-established"
    // Older readers require numeric accuracy. Encode missingness in the source field.
    static let missingAccuracySourcePrefix = "shuttermap.v1.missingAccuracy/"

    static func makeRecord(
        _ point: LocationPoint,
        zoneID: CKRecordZone.ID,
        existingRecord: CKRecord? = nil
    ) -> CKRecord {
        let recordID = CKRecord.ID(
            recordName: point.id.uuidString,
            zoneID: zoneID
        )
        let record = existingRecord
            ?? CKRecord(recordType: "LocationPoint", recordID: recordID)
        record["timestamp"] = point.timestamp as CKRecordValue
        record["latitude"] = point.latitude as CKRecordValue
        record["longitude"] = point.longitude as CKRecordValue
        record["altitude"] = point.measuredAltitude.map { $0 as CKRecordValue }
        record["accuracy"] = point.horizontalAccuracy as CKRecordValue
        let source = point.measuredHorizontalAccuracy == nil
            ? missingAccuracySourcePrefix + point.source.rawValue
            : point.source.rawValue
        record["source"] = source as CKRecordValue
        return record
    }
}
