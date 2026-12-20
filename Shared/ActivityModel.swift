import ActivityKit
struct TransferAttributes:ActivityAttributes {
    struct ContentState:Codable,Hashable {
        var progress:Double
        var detail:String
        var total:Int
        var ended:Bool
    }
    var title:String
}
