import Foundation
import XCTest
@testable import MomentsCore

/// Quantitative synthetic A/B benchmarks for Face Clustering v2 (B-F1 through B-F5).
/// Uses 100% deterministic seeded 128-dimensional synthetic L2 unit vectors.
final class PeopleGroupingV2BenchmarkTests: XCTestCase {
    // MARK: - Deterministic Synthetic Generator

    private struct SeededRNG {
        private var state: UInt64
        init(seed: UInt64) { self.state = seed }

        mutating func nextUInt64() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state
        }

        mutating func nextUniform() -> Double {
            Double(nextUInt64() >> 11) / Double(UInt64(1) << 53)
        }

        mutating func nextNormal() -> Double {
            let u1 = max(1e-12, nextUniform())
            let u2 = nextUniform()
            return (-2.0 * log(u1)).squareRoot() * cos(2.0 * .pi * u2)
        }

        mutating func unitVector(dim: Int = 128) -> [Double] {
            var v = (0..<dim).map { _ in nextNormal() }
            let norm = v.reduce(0.0) { $0 + $1 * $1 }.squareRoot()
            if norm > 0 { for i in v.indices { v[i] /= norm } }
            return v
        }

        /// Samples a 128-d unit vector at an approximate cosine distance `targetCosineDistance`
        /// from `prototype` by mixing an orthogonal random unit vector.
        mutating func perturbed(from prototype: [Double], cosineDistance target: Double) -> [Float] {
            let dim = prototype.count
            var ortho = (0..<dim).map { _ in nextNormal() }
            var dot = 0.0
            for i in 0..<dim { dot += ortho[i] * prototype[i] }
            for i in 0..<dim { ortho[i] -= dot * prototype[i] }
            let oNorm = ortho.reduce(0.0) { $0 + $1 * $1 }.squareRoot()
            if oNorm > 0 { for i in 0..<dim { ortho[i] /= oNorm } }
            let cosTheta = max(-1.0, min(1.0, 1.0 - target))
            let sinTheta = max(0.0, 1.0 - cosTheta * cosTheta).squareRoot()
            var out = [Float](repeating: 0, count: dim)
            for i in 0..<dim {
                out[i] = Float(cosTheta * prototype[i] + sinTheta * ortho[i])
            }
            return out
        }
    }

    /// Creates a unit vector at exact cosine distance `d` from `base` along an
    /// orthogonal direction `ortho` (also unit, orthogonal to `base`).
    private func mix(_ base: [Double], _ ortho: [Double], cosineDistance d: Double) -> [Double] {
        let cosT = 1.0 - d
        let sinT = max(0.0, 1.0 - cosT * cosT).squareRoot()
        return zip(base, ortho).map { cosT * $0 + sinT * $1 }
    }

    private func gramSchmidt(_ raw: [[Double]]) -> [[Double]] {
        var basis: [[Double]] = []
        for vec in raw {
            var v = vec
            for b in basis {
                let dot = zip(v, b).reduce(0.0) { $0 + $1.0 * $1.1 }
                for i in v.indices { v[i] -= dot * b[i] }
            }
            let norm = v.reduce(0.0) { $0 + $1 * $1 }.squareRoot()
            if norm > 0 { for i in v.indices { v[i] /= norm } }
            basis.append(v)
        }
        return basis
    }

    // MARK: - Metrics (B-Cubed Precision / Recall / F1, Pairwise False-Merge, ARI)

    private struct ClusteringMetrics {
        let bCubedPrecision: Double
        let bCubedRecall: Double
        let bCubedF1: Double
        let pairwiseFalseMergeRate: Double
    }

    private func evaluate(plan: PeopleGroupingPlan, truth: [Int]) -> ClusteringMetrics {
        var predicted = Array(repeating: -1, count: truth.count)
        for (gi, group) in plan.groups.enumerated() {
            for idx in group { predicted[idx] = gi }
        }
        var nextLoose = plan.groups.count
        for idx in plan.loose {
            predicted[idx] = nextLoose
            nextLoose += 1
        }
        return evaluate(predicted: predicted, truth: truth)
    }

    private func evaluate(predicted: [Int], truth: [Int]) -> ClusteringMetrics {
        let n = truth.count
        guard n > 0 else { return ClusteringMetrics(bCubedPrecision: 1, bCubedRecall: 1, bCubedF1: 1, pairwiseFalseMergeRate: 0) }
        var byCluster: [Int: [Int]] = [:]
        var byTruth: [Int: [Int]] = [:]
        for i in 0..<n {
            byCluster[predicted[i], default: []].append(i)
            byTruth[truth[i], default: []].append(i)
        }
        var precSum = 0.0
        var recSum = 0.0
        for i in 0..<n {
            let cMembers = byCluster[predicted[i]] ?? []
            let tMembers = byTruth[truth[i]] ?? []
            let same = cMembers.filter { truth[$0] == truth[i] }.count
            precSum += Double(same) / Double(max(1, cMembers.count))
            recSum += Double(same) / Double(max(1, tMembers.count))
        }
        let prec = precSum / Double(n)
        let rec = recSum / Double(n)
        let f1 = (prec + rec) > 0 ? 2 * prec * rec / (prec + rec) : 0

        var totalSameClusterPairs = 0
        var falseMergePairs = 0
        for members in byCluster.values where members.count > 1 {
            for a in 0..<members.count {
                for b in (a + 1)..<members.count {
                    totalSameClusterPairs += 1
                    if truth[members[a]] != truth[members[b]] {
                        falseMergePairs += 1
                    }
                }
            }
        }
        let fmr = totalSameClusterPairs > 0 ? Double(falseMergePairs) / Double(totalSameClusterPairs) : 0.0
        return ClusteringMetrics(bCubedPrecision: prec, bCubedRecall: rec, bCubedF1: f1, pairwiseFalseMergeRate: fmr)
    }

    private func adjustedRandIndex(_ a: [Int], _ b: [Int]) -> Double {
        let n = a.count
        guard n >= 2 else { return 1.0 }
        var contingency: [Int: [Int: Int]] = [:]
        var rowSum: [Int: Int] = [:]
        var colSum: [Int: Int] = [:]
        for i in 0..<n {
            contingency[a[i], default: [:]][b[i], default: 0] += 1
            rowSum[a[i], default: 0] += 1
            colSum[b[i], default: 0] += 1
        }
        func comb2(_ x: Int) -> Double { Double(x * (x - 1)) / 2.0 }
        var indexSum = 0.0
        for row in contingency.values {
            for count in row.values { indexSum += comb2(count) }
        }
        let sumA = rowSum.values.reduce(0.0) { $0 + comb2($1) }
        let sumB = colSum.values.reduce(0.0) { $0 + comb2($1) }
        let total = comb2(n)
        guard total > 0 else { return 1.0 }
        let expected = (sumA * sumB) / total
        let maxIndex = 0.5 * (sumA + sumB)
        let denom = maxIndex - expected
        return denom == 0 ? 1.0 : (indexSum - expected) / denom
    }

    // MARK: - B-F1: Chaining Resistance (Single-Link Avalanche Prevention)

    func testBF1ChainingResistancePreventsABCBridgeMerge() throws {
        var rng = SeededRNG(seed: 101)
        let basis = gramSchmidt((0..<4).map { _ in rng.unitVector(dim: 128) })
        // Construct 3 identities A, B, C in a plane:
        // d(A, B) = 0.54 (< 0.62), d(B, C) = 0.54 (< 0.62), d(A, C) ~ 0.99 (> 0.62).
        // Under unconstrained Union-Find in Step 3, A-B and B-C chain into A+B+C.
        let angleAB = acos(1.0 - 0.54)
        let protoA = basis[0]
        let protoB = zip(basis[0], basis[1]).map { cos(angleAB) * $0 + sin(angleAB) * $1 }
        let protoC = zip(basis[0], basis[1]).map { cos(2 * angleAB) * $0 + sin(2 * angleAB) * $1 }

        var faces: [PeopleGroupingFace] = []
        var truth: [Int] = []
        let protos = [protoA, protoB, protoC]
        for (pid, proto) in protos.enumerated() {
            for i in 0..<15 {
                // Identities A (0) and C (2) co-occur in 2 shared photos.
                let photoID: String
                if (pid == 0 || pid == 2) && i < 2 {
                    photoID = "shared-ac-\(i)"
                } else {
                    photoID = "p-\(pid)-\(i)"
                }
                faces.append(PeopleGroupingFace(
                    embedding: rng.perturbed(from: proto, cosineDistance: 0.08 + rng.nextUniform() * 0.06),
                    quality: 0.85,
                    photoID: photoID,
                    day: Double(100 + i),
                    id: "f-\(pid)-\(i)"
                ))
                truth.append(pid)
            }
        }

        // Verify baseline Step 3 Union-Find WOULD have chained if edges (A,B) and (B,C) existed.
        let baselineUnionFind = FaceGroupingMath.components(count: 3, edges: [(0, 1), (1, 2)])
        XCTAssertEqual(Set(baselineUnionFind).count, 1, "Baseline unconstrained Union-Find collapses A-B-C")

        // Candidate v2 grouping with constrained complete-centroid + same-photo protection.
        let plan = try XCTUnwrap(PeopleGrouping.plan(faces))
        let metrics = evaluate(plan: plan, truth: truth)

        // Verify A and C never land in the same group.
        let groupsOfA = Set(plan.groups.indices.filter { gi in plan.groups[gi].contains { truth[$0] == 0 } })
        let groupsOfC = Set(plan.groups.indices.filter { gi in plan.groups[gi].contains { truth[$0] == 2 } })
        XCTAssertTrue(groupsOfA.isDisjoint(with: groupsOfC), "A and C must stay strictly separated")
        XCTAssertEqual(metrics.pairwiseFalseMergeRate, 0.0, accuracy: 1e-9, "B-F1 pairwise false-merge rate must be 0%")
        XCTAssertGreaterThanOrEqual(metrics.bCubedPrecision, 0.99)
        print("FACE-BENCH-V2 B-F1 falseMerge=\(metrics.pairwiseFalseMergeRate) prec=\(String(format: "%.4f", metrics.bCubedPrecision)) rec=\(String(format: "%.4f", metrics.bCubedRecall)) groups=\(plan.groups.count)")
    }

    // MARK: - B-F2: Co-occurring Lookalike Twins + Poor Face Protection

    func testBF2CoOccurringTwinsNeverMergeInStep3OrStep2() throws {
        var rng = SeededRNG(seed: 202)
        let basis = gramSchmidt((0..<4).map { _ in rng.unitVector(dim: 128) })
        // Two very similar people (centroid distance 0.54 < mergeDcent 0.62) who
        // appear together in 5 shared photos.
        let twinA = basis[0]
        let twinB = mix(basis[0], basis[1], cosineDistance: 0.54)

        var faces: [PeopleGroupingFace] = []
        var truth: [Int] = []
        // Realistic SFace intra-cluster variance (~0.24) keeps Twin A and Twin B
        // as two distinct Step 1 cards (average pairwise distance ~0.74 > auto 0.62)
        // whose unit centroids sit 0.54 apart (< mergeDcent 0.62), directly
        // exercising Step 3's `sharesPhoto` co-occurrence guard!
        for i in 0..<20 {
            let sharedPhoto = i < 5 ? "twin-shared-\(i)" : nil
            faces.append(PeopleGroupingFace(
                embedding: rng.perturbed(from: twinA, cosineDistance: 0.22 + rng.nextUniform() * 0.06),
                quality: 0.85,
                photoID: sharedPhoto ?? "twinA-\(i)",
                day: Double(200 + i),
                id: "ta-\(i)"
            ))
            truth.append(0)
            faces.append(PeopleGroupingFace(
                embedding: rng.perturbed(from: twinB, cosineDistance: 0.22 + rng.nextUniform() * 0.06),
                quality: 0.85,
                photoID: sharedPhoto ?? "twinB-\(i)",
                day: Double(200 + i),
                id: "tb-\(i)"
            ))
            truth.append(1)
        }
        // Add 8 low-quality blurry faces (4 per twin) in their own photos.
        for i in 0..<4 {
            faces.append(PeopleGroupingFace(
                embedding: rng.perturbed(from: twinA, cosineDistance: 0.22),
                quality: 0.30,
                photoID: "blurA-\(i)",
                day: Double(250 + i),
                id: "ba-\(i)"
            ))
            truth.append(0)
            faces.append(PeopleGroupingFace(
                embedding: rng.perturbed(from: twinB, cosineDistance: 0.22),
                quality: 0.30,
                photoID: "blurB-\(i)",
                day: Double(250 + i),
                id: "bb-\(i)"
            ))
            truth.append(1)
        }

        let plan = try XCTUnwrap(PeopleGrouping.plan(faces))
        let metrics = evaluate(plan: plan, truth: truth)

        // Count same-photo collisions in any group.
        var samePhotoMerges = 0
        for group in plan.groups {
            var seenPhotos = Set<String>()
            for idx in group {
                if !seenPhotos.insert(faces[idx].photoID).inserted {
                    samePhotoMerges += 1
                }
            }
        }
        XCTAssertEqual(samePhotoMerges, 0, "B-F2 co-occurring twins must have 0 same-photo merges")
        XCTAssertEqual(metrics.pairwiseFalseMergeRate, 0.0, accuracy: 1e-9)
        XCTAssertGreaterThanOrEqual(metrics.bCubedF1, 0.96)
        print("FACE-BENCH-V2 B-F2 samePhotoMerges=\(samePhotoMerges) f1=\(String(format: "%.4f", metrics.bCubedF1)) prec=\(String(format: "%.4f", metrics.bCubedPrecision)) rec=\(String(format: "%.4f", metrics.bCubedRecall))")
    }

    // MARK: - B-F3: Sunglasses / Lighting Variance Recall

    func testBF3LightingAndSunglassesDriftPreservesHighRecallAndPrecision() throws {
        var rng = SeededRNG(seed: 303)
        let basis = gramSchmidt((0..<5).map { _ in rng.unitVector(dim: 128) })
        let mainProto = basis[0]
        let otherA = basis[2]
        let otherB = basis[3]

        var faces: [PeopleGroupingFace] = []
        var truth: [Int] = []
        // 40 clear faces of identity 0 across days 100..119
        for i in 0..<40 {
            faces.append(PeopleGroupingFace(
                embedding: rng.perturbed(from: mainProto, cosineDistance: 0.12 + rng.nextUniform() * 0.08),
                quality: 0.85,
                photoID: "main-\(i)",
                day: Double(100 + (i % 20)),
                id: "m-\(i)"
            ))
            truth.append(0)
        }
        // 12 sunglasses/backlight faces of identity 0 taken across varied angles
        // and lighting (cosine distance 0.42..0.58 from mainProto) on the same outings.
        for i in 0..<12 {
            let drift = 0.42 + Double(i % 4) * 0.05
            faces.append(PeopleGroupingFace(
                embedding: rng.perturbed(from: mainProto, cosineDistance: drift),
                quality: 0.70,
                photoID: "sunglass-\(i)",
                day: Double(100 + (i % 12)),
                id: "sg-\(i)"
            ))
            truth.append(0)
        }
        // Two distinct other people (15 faces each)
        for (pid, proto) in [(1, otherA), (2, otherB)] {
            for i in 0..<15 {
                faces.append(PeopleGroupingFace(
                    embedding: rng.perturbed(from: proto, cosineDistance: 0.14),
                    quality: 0.85,
                    photoID: "other-\(pid)-\(i)",
                    day: Double(100 + i),
                    id: "o-\(pid)-\(i)"
                ))
                truth.append(pid)
            }
        }

        let plan = try XCTUnwrap(PeopleGrouping.plan(faces))
        let metrics = evaluate(plan: plan, truth: truth)
        XCTAssertGreaterThanOrEqual(metrics.bCubedRecall, 0.92, "B-F3 recall across lighting/sunglasses drift must be >= 0.92")
        XCTAssertGreaterThanOrEqual(metrics.bCubedPrecision, 0.98, "B-F3 precision must be >= 0.98")
        print("FACE-BENCH-V2 B-F3 prec=\(String(format: "%.4f", metrics.bCubedPrecision)) rec=\(String(format: "%.4f", metrics.bCubedRecall)) f1=\(String(format: "%.4f", metrics.bCubedF1))")
    }

    // MARK: - B-F4: Must-Not-Link & Rule 5 Fallback to True Identity

    func testBF4MustNotLinkAndRule5FallbackRecallsTrueIdentity100Percent() throws {
        var rng = SeededRNG(seed: 404)
        let basis = gramSchmidt((0..<4).map { _ in rng.unitVector(dim: 128) })
        // P1 and P2 are similar (cosine distance 0.48).
        let p1Proto = basis[0]
        let p2Proto = mix(basis[0], basis[1], cosineDistance: 0.48)
        // Construct an intermediate direction closer to P1 (d ~ 0.14) and also close to P2 (d ~ 0.18 < 0.55).
        let angleP1P2 = acos(1.0 - 0.48)
        let midAngle = angleP1P2 * 0.47 // slightly closer to P1 than P2
        let midProto = zip(basis[0], basis[1]).map { cos(midAngle) * $0 + sin(midAngle) * $1 }

        var faces: [PeoplePlannerFace] = []
        // 5 confirmed faces for P1, 5 confirmed faces for P2
        for i in 0..<5 {
            faces.append(PeoplePlannerFace(
                id: "p1-\(i)",
                embedding: p1Proto.map(Float.init),
                quality: 0.9,
                photoID: "photo-p1-\(i)",
                day: Double(10 + i),
                personID: "P1",
                isUserConfirmed: true,
                rejectedPersonIDs: []
            ))
            faces.append(PeoplePlannerFace(
                id: "p2-\(i)",
                embedding: p2Proto.map(Float.init),
                quality: 0.9,
                photoID: "photo-p2-\(i)",
                day: Double(20 + i),
                personID: "P2",
                isUserConfirmed: true,
                rejectedPersonIDs: []
            ))
        }
        // 10 faces truly belonging to P2, slightly closer to P1 than P2,
        // with `rejectedPersonIDs = {"P1"}` (user clicked "Not P1").
        for i in 0..<10 {
            faces.append(PeoplePlannerFace(
                id: "target-p2-\(i)",
                embedding: midProto.map(Float.init),
                quality: 0.35, // poor quality -> hits Step 2 / Rule 5 fallback
                photoID: "photo-target-\(i)",
                day: Double(50 + i),
                personID: nil,
                isUserConfirmed: false,
                rejectedPersonIDs: ["P1"]
            ))
        }

        // Tighten grouping parameters so the 10 target faces test Rule 5 fallback cleanly too.
        var params = PeopleGroupingParameters()
        params.auto = 0.25
        let result = try XCTUnwrap(PeopleAssignmentPlanner.plan(faces, parameters: params, personAttach: 0.55))
        let byID = Dictionary(uniqueKeysWithValues: result.assignments.map { ($0.faceID, $0) })

        var assignedToP2 = 0
        var mustNotLinkViolations = 0
        for i in 0..<10 {
            let a = byID["target-p2-\(i)"]
            if a?.personID == "P2" { assignedToP2 += 1 }
            if a?.personID == "P1" { mustNotLinkViolations += 1 }
        }
        XCTAssertEqual(mustNotLinkViolations, 0, "B-F4 must-not-link violations must be 0")
        XCTAssertEqual(assignedToP2, 10, "B-F4 all 10/10 faces must fall back to P2 (Recall = 100%)")
        print("FACE-BENCH-V2 B-F4 recalledP2=\(assignedToP2)/10 mustNotLinkViolations=\(mustNotLinkViolations)")
    }

    // MARK: - B-F5: Fast Interruptible kNN & Incremental Chunk Stability

    func testBF5FastInterruptibleKNNAndIncrementalChunkStability() throws {
        // Part 1: Cooperative cancellation of nearestNeighbours responds in < 100 ms.
        var rng = SeededRNG(seed: 505)
        let cancelCount = 4_000
        let cancelVectors: [[Double]] = (0..<cancelCount).map { _ in rng.unitVector(dim: 128) }
        var stopChecks = 0
        let cancelStart = ContinuousClock.now
        let stoppedResult = FaceGroupingMath.nearestNeighbours(cancelVectors, k: 15, shouldStop: {
            stopChecks += 1
            return stopChecks >= 2
        })
        let cancelElapsed = ContinuousClock.now - cancelStart
        XCTAssertNil(stoppedResult, "nearestNeighbours must abort cleanly when shouldStop fires")
        XCTAssertLessThan(cancelElapsed, .milliseconds(100), "Cancellation must respond in < 100 ms")

        // Part 2: Measure kNN throughput on 1,200 x 128 vectors and verify exact match against small slice.
        let benchN = 1_200
        let benchVectors: [[Double]] = (0..<benchN).map { _ in rng.unitVector(dim: 128) }
        let knnStart = ContinuousClock.now
        let knn = try XCTUnwrap(FaceGroupingMath.nearestNeighbours(benchVectors, k: 15, shouldStop: { false }))
        let knnElapsed = ContinuousClock.now - knnStart
        XCTAssertEqual(knn.indices.count, benchN)
        XCTAssertEqual(knn.indices[0].count, 15)
        // Verify row 0's top-15 matches brute-force distance order.
        var row0Pairs: [(Double, Int)] = []
        row0Pairs.reserveCapacity(benchN - 1)
        for other in 1..<benchN {
            row0Pairs.append((FaceGroupingMath.cosineDistance(benchVectors[0], benchVectors[other]), other))
        }
        row0Pairs.sort { lhs, rhs in lhs.0 == rhs.0 ? lhs.1 < rhs.1 : lhs.0 < rhs.0 }
        let row0Expected: [Int] = row0Pairs.prefix(15).map { $0.1 }
        XCTAssertEqual(knn.indices[0], row0Expected)

        // Part 3: Incremental chunk stability (ARI >= 0.98 when new photos are prepended).
        let peopleCount = 12
        let prototypes = gramSchmidt((0..<peopleCount).map { _ in rng.unitVector(dim: 128) })
        var initialFaces: [PeopleGroupingFace] = []
        for pid in 0..<peopleCount {
            for i in 0..<20 {
                initialFaces.append(PeopleGroupingFace(
                    embedding: rng.perturbed(from: prototypes[pid], cosineDistance: 0.14 + rng.nextUniform() * 0.05),
                    quality: 0.65 + rng.nextUniform() * 0.30,
                    photoID: "init-\(pid)-\(i)",
                    day: Double(100 + i),
                    id: String(format: "init-%02d-%03d", pid, i)
                ))
            }
        }
        var extraFaces: [PeopleGroupingFace] = []
        for pid in 0..<peopleCount {
            for i in 0..<5 {
                extraFaces.append(PeopleGroupingFace(
                    embedding: rng.perturbed(from: prototypes[pid], cosineDistance: 0.14 + rng.nextUniform() * 0.05),
                    quality: 0.65 + rng.nextUniform() * 0.30,
                    photoID: "new-\(pid)-\(i)",
                    day: Double(500 + i),
                    id: String(format: "new-%02d-%03d", pid, i)
                ))
            }
        }
        // Prepend new faces (simulating `createdAt DESC` query order after a new import!).
        let combinedFaces = extraFaces + initialFaces

        var params = PeopleGroupingParameters()
        params.chunkSize = 100 // forces multiple chunks on 240 / 300 faces
        let planBefore = try XCTUnwrap(PeopleGrouping.plan(initialFaces, parameters: params))
        let planAfter = try XCTUnwrap(PeopleGrouping.plan(combinedFaces, parameters: params))

        func labelsByFaceID(plan: PeopleGroupingPlan, faces: [PeopleGroupingFace]) -> [String: Int] {
            var map: [String: Int] = [:]
            for (gi, g) in plan.groups.enumerated() {
                for idx in g { map[faces[idx].id] = gi }
            }
            var looseID = plan.groups.count
            for idx in plan.loose {
                map[faces[idx].id] = looseID
                looseID += 1
            }
            return map
        }
        let beforeMap = labelsByFaceID(plan: planBefore, faces: initialFaces)
        let afterMap = labelsByFaceID(plan: planAfter, faces: combinedFaces)
        let oldIDs = initialFaces.map(\.id)
        let ari = adjustedRandIndex(oldIDs.map { beforeMap[$0] ?? -1 }, oldIDs.map { afterMap[$0] ?? -1 })

        XCTAssertGreaterThanOrEqual(ari, 0.98, "B-F5 incremental import ARI must be >= 0.98")
        print("FACE-BENCH-V2 B-F5 cancelLatency=\(cancelElapsed) knn1200=\(knnElapsed) incrementalARI=\(String(format: "%.4f", ari))")
    }
}
