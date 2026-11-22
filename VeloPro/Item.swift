//
//  Item.swift
//  VeloPro
//
//  Created by Aaron on 11/22/26.
//

import Foundation
import SwiftData

@Model
final class Item {
    var timestamp: Date
    
    init(timestamp: Date) {
        self.timestamp = timestamp
    }
}
