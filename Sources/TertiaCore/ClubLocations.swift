import Foundation

public struct ClubLocation: Equatable, Sendable {
    public let address: String
    public let latitude: Double
    public let longitude: Double

    public init(address: String, latitude: Double, longitude: Double) {
        self.address = address; self.latitude = latitude; self.longitude = longitude
    }
}

public enum ClubLocations {
    public static let byClubId: [Int: ClubLocation] = [
        199: ClubLocation(address: "Ground Floor, Prospect Way, Battersea Power Station, London SW11 8BH", latitude: 51.480377, longitude: -0.1441587),
        39: ClubLocation(address: "16-19 Canada Square, London E14 5ER", latitude: 51.5047861, longitude: -0.0167412),
        220: ClubLocation(address: "19 Mallord St, London SW3 6AP", latitude: 51.4855223, longitude: -0.1746629),
        43: ClubLocation(address: "40 Mark Lane, London EC3R 7AT", latitude: 51.5101381, longitude: -0.0807211),
        201: ClubLocation(address: "Lavender Hill, London SW11 1LN", latitude: 51.4637335, longitude: -0.1665724),
        123: ClubLocation(address: "15 Esther Anne Pl, London N1 1UL", latitude: 51.5389189, longitude: -0.1036773),
        51: ClubLocation(address: "Bulstrode Place, Marylebone, London W1U 2HU", latitude: 51.5182686, longitude: -0.1501857),
        171: ClubLocation(address: "22 Clarges Street, London W1J 5FA", latitude: 51.5075645, longitude: -0.1460225),
        177: ClubLocation(address: "16 South Place, London EC2M 2AQ", latitude: 51.5189856, longitude: -0.087239),
        221: ClubLocation(address: "31 Warwick Lane, London EC4M 7BW", latitude: 51.5143089, longitude: -0.0990718),
        222: ClubLocation(address: "NW6 Queen's Park, London", latitude: 51.537703, longitude: -0.2065969),
        218: ClubLocation(address: "Richmond, London TW9", latitude: 51.4673351, longitude: -0.2995367),
        52: ClubLocation(address: "67 Brewer Street, Soho, London W1F 9US", latitude: 51.5111909, longitude: -0.1359601),
        219: ClubLocation(address: "The Whiteley, Queensway, London W2 4YN", latitude: 51.5137446, longitude: -0.1877384),
        63: ClubLocation(address: "2b More London Riverside, London SE1 2AP", latitude: 51.5052396, longitude: -0.0804341),
        187: ClubLocation(address: "4 Queen's Rd, Wimbledon, London SW19 8YE", latitude: 51.4208125, longitude: -0.205039),
        200: ClubLocation(address: "14 Charter St, London E14 5GZ", latitude: 51.5021297, longitude: -0.0116749),
    ]

    public static func lookup(clubId: Int?, clubName: String) -> ClubLocation? {
        if let clubId, let direct = byClubId[clubId] { return direct }
        let normalized = normalize(clubName)
        guard !normalized.isEmpty,
              let match = Club.defaultClubs.first(where: { normalize($0.name) == normalized })
        else { return nil }
        return byClubId[match.id]
    }

    public static func formattedLocation(clubId: Int?, clubName: String) -> String {
        let club = clubName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let loc = lookup(clubId: clubId, clubName: club) else {
            return club.isEmpty ? "Third Space" : "Third Space \(club)"
        }
        return club.isEmpty ? loc.address : "Third Space \(club), \(loc.address)"
    }

    private static func normalize(_ s: String) -> String {
        s.replacingOccurrences(of: "’", with: "'").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
