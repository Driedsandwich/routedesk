"""Generate synthetic English requests. Test sentence patterns are held out."""
import argparse
import json
import random

LABELS = ("review", "refund", "redeliver")

TRAIN = {
    "refund": [
        "please refund my purchase", "I want a refund", "issue a full refund",
        "I need you to reimburse me", "please reimburse this order",
        "reimburse the amount charged", "can I get reimbursed",
        "give me my money back", "I want my money back", "send my money back",
        "I would like my payment back", "can you put the money back in my wallet",
        "return my payment", "please return what I paid", "return the funds to me",
        "put the funds back in my wallet", "credit my wallet with the purchase price",
        "please credit the charge back", "credit my payment back to me",
        "can you reverse the charge", "reverse the payment for this order",
        "undo the charge and return the money", "undo my payment",
        "cancel the sale and give my money back", "cancel this order and return my payment",
        "I changed my mind and want a refund", "nothing arrived and I want the money back",
        "the link is broken so please refund me", "the download failed please return my payment",
        "I was billed twice please refund the duplicate charge", "I paid in error please reverse it",
        "give back what I spent", "give me back what I paid",
        "could you repay the amount I spent", "repay what I paid",
        "please send the payment back to my account", "pay back the purchase price",
        "I am asking for my money to be returned", "I want the amount charged back",
    ],
    "redeliver": [
        "please resend the download", "can you resend my item", "resend the access code please",
        "please redeliver the product", "could you reissue my code", "reissue the download link",
        "send the item again", "send my purchase again", "send the download again",
        "send me the link one more time", "please send the code a second time",
        "can I get another copy", "please send another copy of my file",
        "deliver my purchase once more", "deliver the download a second time",
        "I lost my code please send a new one", "I deleted the email please send it again",
        "the first copy never arrived please send another", "the link expired please send a fresh one",
        "I need a replacement download link", "please give me a fresh access link",
        "please give me another copy of the digital item", "make the file available again",
        "could you send over a replacement file", "the file did not arrive could you send it again",
        "I need the purchase sent to me again", "try sending the file again please",
        "send another code to my inbox", "could you deliver the link again",
        "can you get me a new copy of what I bought", "replace my missing access code",
        "please repeat the delivery", "deliver it to me again", "try the delivery one more time",
        "please post another download link", "share the access link with me again",
        "the first delivery failed please deliver another copy", "send a fresh download to me",
    ],
    "review": [
        "where is my order", "the file has not arrived", "it never came",
        "I did not receive my download", "nothing has come through", "I cannot find the download",
        "the download seems missing", "something is wrong with my order", "I need some help",
        "please check what happened to my purchase", "could somebody look into this",
        "I think it says the payment is pending", "I cannot open the file what do I do",
        "did my order go through", "why was I billed twice", "is anyone there",
        "what are your shop hours", "thanks for the great artwork", "can I change my display name",
        "how large is the file", "can I download it on a phone", "do you sell gift cards",
        "can you tell me your refund policy", "do you issue refunds on this item",
        "how does a refund work", "do not refund my payment", "I do not want a refund",
        "please do not send it again", "I already received it do not resend",
        "I got it in the end no need to redeliver", "is it possible to resend it later",
        "I am not sure if I need a refund or another copy", "refund me or send a replacement",
        "please refund and resend the order", "should I ask you to resend or refund",
        "I did not ask for my money back", "do not send my money back yet",
        "please do not reverse my charge", "I no longer need a replacement link",
        "do not give me another copy", "I might want you to send it again but I am not sure",
        "what does resend mean", "which address would you send a refund to",
        "I gave back my friend's money", "give me directions to your shop",
        "I want information about the return policy", "can you show me a sample download",
        "the file looks different from what I expected", "the code I got is not working",
        "the link opens a blank page", "do not cancel the sale",
        "no refund is needed thank you", "no need to send another copy",
    ],
}

TEST = {
    "refund": [
        "please put the purchase money back in my account",
        "I would like you to give back the funds I spent",
        "can the money I paid be returned to my wallet",
        "please credit my wallet back for this sale",
        "could you send the amount I paid back",
        "I was charged by mistake and want that payment returned",
        "give me back the amount you charged",
        "the product is unusable please return the purchase price",
        "I'd like the funds back in my account",
        "can you undo the card charge for me",
        "please repay the cost of this download",
        "would you reimburse what I spent on the file",
        "would you refund the cost to my wallet",
        "could you reverse today's payment for this item",
        "my order never turned up and I want a refund",
        "I paid twice would you credit back the extra payment",
        "cancel my purchase and send back the money",
        "could you return the money from this sale",
        "I would appreciate getting back what I paid",
        "I bought the wrong thing and need to get my funds back",
    ],
    "redeliver": [
        "could you share a new link to my purchase",
        "I lost the original can you send me a fresh copy",
        "the first link timed out please deliver a fresh one",
        "please let me have the same file one more time",
        "would you send me the download a second time",
        "the package never arrived can you deliver it again",
        "can I have a replacement link for the digital product",
        "I'd like you to generate another access code",
        "email me a copy of my purchase again please",
        "I wiped my inbox could you share the code again",
        "would you repeat my delivery please",
        "try sending over a fresh file",
        "can you supply another download link for this order",
        "please send me a fresh copy of the item",
        "can you reissue a valid code for what I purchased",
        "would you resend my files after the first link expired",
        "please redeliver my download when you can",
        "the attachment failed please send one more copy",
        "I'd like another download of the file I purchased",
        "the delivery did not work could you send a replacement code",
    ],
    "review": [
        "my purchase shows as delivered but nothing came through",
        "the download is nowhere in my inbox",
        "the code has not turned up",
        "help I see a blank screen after payment",
        "can someone check the status of this order",
        "what formats does this shop support",
        "I love the design you used",
        "could you help me update my account name",
        "does this run on a tablet",
        "do you still offer vouchers",
        "is there a refund policy for sale items",
        "I am considering a refund but have not decided",
        "please don't refund or send the purchase again",
        "can you explain when you resend a link",
        "I do not need another copy after all",
        "I found the file please do not redeliver it",
        "can I have a refund or can you send another copy",
        "refund me and send the file again please",
        "I was overcharged can you check",
        "please check why I cannot get into the download",
    ],
}

MIXED_ACTIONS = (
    ("refund my order", "send a fresh copy"),
    ("give me a refund", "deliver it a second time"),
    ("refund the charge", "email me another link"),
    ("give me my money back", "send the item again"),
    ("return my payment", "reissue the code"),
    ("reverse my charge", "send another copy"),
)
AMBIGUOUS = [
    pattern.format(refund=refund, delivery=delivery)
    for refund, delivery in MIXED_ACTIONS
    for pattern in (
        "I am deciding whether to {refund} or {delivery}",
        "please {refund} and {delivery}",
        "could you {refund} or maybe {delivery}",
        "don't {refund} and don't {delivery} yet",
    )
] + [
    "don't refund me I found the code", "please don't send a fresh copy",
    "don't resend the purchase", "please don't give me my money back",
    "do not email me the file again", "no need to send me the link again",
    "what happens if you send another copy", "how do you reissue codes",
    "could you explain the redelivery process", "when do you normally resend requests",
    "can you explain how I may receive a replacement copy",
    "how long does it take before you resend the file",
    "nothing has arrived in my inbox yet", "there is no attachment in the email",
]
TRAIN["review"].extend(AMBIGUOUS)

PREFIXES = ("", "hello, ", "hi there, ", "excuse me, ")
SUFFIXES = ("", ".", " thanks", " when you have a chance", " if possible")


def examples(split):
    rows = []
    for label, patterns in (TRAIN if split == "train" else TEST).items():
        for text in patterns:
            variants = [text]
            if split == "train":
                variants.extend(prefix + text + suffix for prefix, suffix in zip(PREFIXES[1:], SUFFIXES[2:]))
                variants.extend([text.upper(), text + "?"])
            rows.extend({"text": variant, "label": label} for variant in variants)
    random.Random(76).shuffle(rows)
    return rows


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("split", choices=("train", "test"))
    print(json.dumps(examples(parser.parse_args().split), indent=2))
