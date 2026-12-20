import Foundation

/// 本地人物聚类：按人脸特征的相似度做贪心分组，不依赖云端。
/// 两种特征分开聚类：装了人脸模型时按身份相似（余弦距离），
/// 没装时退回系统整图特征（欧氏距离，只能按画面相似），阈值各自独立。
/// 阈值偏严，宁可把同一个人拆成两组，也不要把不同人混进一组。
public enum PersonClusterer {
    /// 人脸模型特征：同一人通常 0.2–0.45，不同人 0.6 以上。
    public static let faceJoinDistance: Float = 0.5
    /// 并入前与组内成员的上限，比中心松一点点，挡住被「平均脸」带偏的误认。
    public static let faceMemberDistance: Float = 0.62
    /// 系统整图特征：看的是画面相似，只能收得更紧。
    public static let sceneJoinDistance: Float = 0.45
    public static let sceneMemberDistance: Float = 0.55
    /// 大分组里最多比对多少张脸：全量比对在几万张脸上太慢，均匀抽样足够挡住离群脸。
    private static let sampleLimit = 12

    /// 输入全库人脸记录，输出至少两张脸的分组；单张脸不构成「人物」，留在索引里不展示。
    public static func clusters(from faces: [FaceRecord]) -> [[FaceRecord]] {
        var out: [[FaceRecord]] = []
        for descriptor in [FaceDescriptor.face, .scene] {
            let subset = faces.filter { $0.descriptor == descriptor }
            out += clusters(from: subset, descriptor: descriptor)
        }
        return out
    }

    private static func clusters(from faces: [FaceRecord],
                                descriptor: FaceDescriptor) -> [[FaceRecord]] {
        guard let expected = faces.first(where: { !$0.vector.isEmpty })?.vector.count else {
            return []
        }
        let usable = faces
            .filter { $0.vector.count == expected }
            .sorted { $0.quality > $1.quality }
        guard !usable.isEmpty else { return [] }

        let joinLimit = descriptor == .face ? faceJoinDistance : sceneJoinDistance
        let memberLimit = descriptor == .face ? faceMemberDistance : sceneMemberDistance

        // 质量高的脸先成为种子，聚类中心更稳定，也更容易把后续同脸吸进来。
        var groups: [[FaceRecord]] = []
        var centroids: [[Float]] = []
        var assets: [Set<Int64>] = []
        for face in usable {
            var match: Int?
            var best = Float.greatestFiniteMagnitude
            for index in groups.indices {
                // 同一张照片里的两张脸不可能是同一个人，直接跳过，
                // 否则合影里的两个相似的人会被并成一个人。
                guard !assets[index].contains(face.assetID) else { continue }
                let value = distance(face.vector, centroids[index], descriptor: descriptor)
                if value < best {
                    best = value
                    match = index
                }
            }
            if let match, best <= joinLimit,
               consistent(face, in: groups[match], descriptor: descriptor, limit: memberLimit) {
                groups[match].append(face)
                assets[match].insert(face.assetID)
                centroids[match] = centroid(groups[match])
            } else {
                groups.append([face])
                centroids.append(face.vector)
                assets.append([face.assetID])
            }
        }
        return groups.filter { $0.count >= 2 }
    }

    /// 与组内均匀抽样的成员逐张比一遍；有任何一张超限就不并入，避免链式误认。
    private static func consistent(_ face: FaceRecord, in group: [FaceRecord],
                                   descriptor: FaceDescriptor, limit: Float) -> Bool {
        let step = max(1, group.count / sampleLimit)
        var index = 0
        while index < group.count {
            if distance(face.vector, group[index].vector, descriptor: descriptor) > limit {
                return false
            }
            index += step
        }
        return true
    }

    private static func distance(_ lhs: [Float], _ rhs: [Float],
                                 descriptor: FaceDescriptor) -> Float {
        guard lhs.count == rhs.count else { return .greatestFiniteMagnitude }
        switch descriptor {
        case .face:
            // 人脸模型向量已归一化，点积就是余弦相似度。
            var dot: Float = 0
            for index in lhs.indices { dot += lhs[index] * rhs[index] }
            return 1 - dot
        case .scene:
            var sum: Float = 0
            for index in lhs.indices {
                let delta = lhs[index] - rhs[index]
                sum += delta * delta
            }
            return sqrt(sum)
        }
    }

    private static func centroid(_ faces: [FaceRecord]) -> [Float] {
        var sum = [Float](repeating: 0, count: faces[0].vector.count)
        for face in faces {
            for index in sum.indices {
                sum[index] += face.vector[index]
            }
        }
        let count = Float(faces.count)
        for index in sum.indices {
            sum[index] /= count
        }
        return sum
    }
}
